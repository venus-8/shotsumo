import KeyboardShortcuts
import XCTest

@testable import ShotSumo

/// `SettingsBackup` — the thin layer between `SettingsSnapshot` and the app's real preference
/// stores (issue #297). `@MainActor` because `KeyboardShortcuts.getShortcut`/`setShortcut` and
/// `SettingsBackup` itself are called on it; hosted, so these tests write to the app's real
/// `UserDefaults.standard` domain the same way `SettingsStoreTests` does, protected by
/// `DefaultsSnapshot` — never a panel, never a real file (that half is exercised by hand; see
/// `SettingsBackup`'s own header comment).
@MainActor
final class SettingsBackupTests: XCTestCase {
    private static let closeEditorAfterCopyKey = "closeEditorAfterCopy"
    private static let closeEditorAfterSaveKey = "closeEditorAfterSave"
    private static let revealInFinderAfterSaveKey = "revealInFinderAfterSave"
    private static let spotlightBorderEnabledKey = "spotlightBorderEnabled"
    private static let saveFormatKey = "saveFormat"
    private static let editorIdleCloseIntervalKey = "editorIdleCloseInterval"
    private static let rememberLastToolAndStyleKey = "rememberLastToolAndStyle"
    private static let lastUsedToolKey = "lastUsedTool"
    private static let lastUsedColorIndexKey = "lastUsedColorIndex"
    private static let lastUsedSizeIndexKey = "lastUsedSizeIndex"
    private static let lastUsedTextSizeKey = "lastUsedTextSize"
    private static let lastUsedStepSizeIndexKey = "lastUsedStepSizeIndex"
    private static let rememberAspectRatioKey = "rememberAspectRatio"

    /// `KeyboardShortcuts`' own on-disk prefix (`userDefaultsPrefix` in `KeyboardShortcuts.swift`)
    /// — spelled out here for the same reason `SettingsStoreTests` spells out `SettingsStore`'s own
    /// keys: the on-disk name is the persistence contract this suite protects, not an
    /// implementation detail to import around.
    private static let hotkeyKeys = [
        "KeyboardShortcuts_captureRegion",
        "KeyboardShortcuts_captureWindow",
        "KeyboardShortcuts_captureFullScreen",
        "KeyboardShortcuts_captureLastRegion",
    ]

    /// The two entitlement-cache keys `testApplyNeverTouchesEntitlementState` proves `apply(_:)`
    /// never writes — `OriginalPurchase.cacheKey` and `ProEntitlement.cacheKey`, spelled out for
    /// the same reason as the keys above.
    private static let entitlementKeys = [
        "grandfatheredEarlyInstall",
        "proEntitlementActive",
    ]

    private var defaults = DefaultsSnapshot()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        defaults.restore()
    }

    private func protectEverything() {
        for key in [
            Self.closeEditorAfterCopyKey, Self.closeEditorAfterSaveKey, Self.revealInFinderAfterSaveKey,
            Self.spotlightBorderEnabledKey, Self.saveFormatKey, Self.editorIdleCloseIntervalKey,
            Self.rememberLastToolAndStyleKey, Self.lastUsedToolKey, Self.lastUsedColorIndexKey,
            Self.lastUsedSizeIndexKey, Self.lastUsedTextSizeKey, Self.lastUsedStepSizeIndexKey,
            Self.rememberAspectRatioKey,
        ] + Self.hotkeyKeys + Self.entitlementKeys {
            defaults.capture(key)
        }
    }

    // MARK: - currentSnapshot()

    /// Reads back exactly what was just written through `SettingsStore` and `KeyboardShortcuts`,
    /// including a hotkey left unbound (`captureFullScreen`, no `initialShortcut`, cleared) — proof
    /// `currentSnapshot()` walks the live stores rather than some cached copy.
    func testCurrentSnapshotReadsLiveValues() {
        protectEverything()

        SettingsStore.revealInFinderAfterSave = false
        SettingsStore.closeEditorAfterCopy = false
        SettingsStore.closeEditorAfterSave = true
        SettingsStore.editorIdleCloseInterval = .sixtyMinutes
        SettingsStore.spotlightBorderEnabled = false
        SettingsStore.saveFormat = .heic
        SettingsStore.rememberLastToolAndStyle = false
        SettingsStore.lastUsedTool = .arrow
        SettingsStore.lastUsedColorIndex = 3
        SettingsStore.lastUsedSizeIndex = 0
        SettingsStore.lastUsedTextSize = 40
        SettingsStore.lastUsedStepSizeIndex = 2
        SettingsStore.rememberAspectRatio = true
        KeyboardShortcuts.setShortcut(.init(carbonKeyCode: 1, carbonModifiers: 256), for: .captureRegion)
        KeyboardShortcuts.setShortcut(nil, for: .captureFullScreen)

        let snapshot = SettingsBackup.currentSnapshot()

        XCTAssertEqual(snapshot.schemaVersion, SettingsSnapshot.currentSchemaVersion)
        XCTAssertEqual(snapshot.revealInFinderAfterSave, false)
        XCTAssertEqual(snapshot.closeEditorAfterCopy, false)
        XCTAssertEqual(snapshot.closeEditorAfterSave, true)
        XCTAssertEqual(snapshot.editorIdleCloseIntervalMinutes, SettingsStore.EditorIdleCloseInterval.sixtyMinutes.rawValue)
        XCTAssertEqual(snapshot.spotlightBorderEnabled, false)
        XCTAssertEqual(snapshot.saveFormat, "heic")
        XCTAssertEqual(snapshot.rememberLastToolAndStyle, false)
        XCTAssertEqual(snapshot.lastUsedTool, Tool.arrow.rawValue)
        XCTAssertEqual(snapshot.lastUsedColorIndex, 3)
        XCTAssertEqual(snapshot.lastUsedSizeIndex, 0)
        XCTAssertEqual(snapshot.lastUsedTextSize, 40)
        XCTAssertEqual(snapshot.lastUsedStepSizeIndex, 2)
        XCTAssertEqual(snapshot.rememberAspectRatio, true)
        XCTAssertEqual(snapshot.hotkeys["captureRegion"], .init(carbonKeyCode: 1, carbonModifiers: 256))
        XCTAssertNil(snapshot.hotkeys["captureFullScreen"], "an unbound hotkey is simply absent from the dictionary")
    }

    // MARK: - apply(_:)

    /// `apply(_:)` writes every field back into the live stores under their documented
    /// `SettingsStore` keys and the real `KeyboardShortcuts` API — the inverse of the test above.
    func testApplyWritesEveryFieldIntoTheLiveStores() {
        protectEverything()

        let snapshot = SettingsSnapshot(
            revealInFinderAfterSave: true,
            closeEditorAfterCopy: false,
            closeEditorAfterSave: false,
            editorIdleCloseIntervalMinutes: SettingsStore.EditorIdleCloseInterval.fiveMinutes.rawValue,
            spotlightBorderEnabled: true,
            saveFormat: "avif",
            rememberLastToolAndStyle: true,
            lastUsedTool: Tool.ellipse.rawValue,
            lastUsedColorIndex: 1,
            lastUsedSizeIndex: 2,
            lastUsedTextSize: 88,
            lastUsedStepSizeIndex: 0,
            rememberAspectRatio: true,
            hotkeys: ["captureWindow": .init(carbonKeyCode: 7, carbonModifiers: 1024)]
        )

        SettingsBackup.apply(snapshot)

        XCTAssertEqual(SettingsStore.revealInFinderAfterSave, true)
        XCTAssertEqual(SettingsStore.closeEditorAfterCopy, false)
        XCTAssertEqual(SettingsStore.closeEditorAfterSave, false)
        XCTAssertEqual(SettingsStore.editorIdleCloseInterval, .fiveMinutes)
        XCTAssertEqual(SettingsStore.spotlightBorderEnabled, true)
        XCTAssertEqual(SettingsStore.saveFormat, .avif)
        XCTAssertEqual(SettingsStore.rememberLastToolAndStyle, true)
        XCTAssertEqual(SettingsStore.lastUsedTool, .ellipse)
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, 1)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 2)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, 88)
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 0)
        XCTAssertEqual(SettingsStore.rememberAspectRatio, true)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: .captureWindow), .init(carbonKeyCode: 7, carbonModifiers: 1024))
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: .captureRegion), "a hotkey absent from the snapshot is cleared, not left alone")
    }

    /// An unrecognised raw value in `saveFormat`/`editorIdleCloseIntervalMinutes`/`lastUsedTool` —
    /// standing in for a file written by a build with a case this one no longer has — falls back
    /// the same way a corrupt `UserDefaults` entry already does in `SettingsStore`, rather than
    /// trapping.
    func testApplyFallsBackOnUnrecognisedRawValuesRatherThanTrapping() {
        protectEverything()

        let snapshot = SettingsSnapshot(
            revealInFinderAfterSave: true,
            closeEditorAfterCopy: true,
            closeEditorAfterSave: true,
            editorIdleCloseIntervalMinutes: 7,
            spotlightBorderEnabled: true,
            saveFormat: "jxl",
            rememberLastToolAndStyle: true,
            lastUsedTool: 999,
            lastUsedColorIndex: 0,
            lastUsedSizeIndex: 0,
            lastUsedTextSize: 20,
            lastUsedStepSizeIndex: 0,
            rememberAspectRatio: false,
            hotkeys: [:]
        )

        SettingsBackup.apply(snapshot)

        XCTAssertEqual(SettingsStore.editorIdleCloseInterval, .fifteenMinutes, "falls back like a corrupt stored value would")
        XCTAssertEqual(SettingsStore.saveFormat, .png, "falls back like a corrupt stored value would")
        XCTAssertEqual(SettingsStore.lastUsedTool, .rectangle, "falls back like a corrupt stored value would")
    }

    // MARK: - Round trip through the real preference domain

    /// `currentSnapshot()` then `apply(_:)` elsewhere restores every field exactly — the shape of
    /// what "Export…" then "Import…" actually does, minus the file and the panels.
    func testCurrentSnapshotThenApplyRoundTripsThroughTheRealPreferenceDomain() {
        protectEverything()

        SettingsStore.revealInFinderAfterSave = false
        SettingsStore.closeEditorAfterCopy = true
        SettingsStore.closeEditorAfterSave = false
        SettingsStore.editorIdleCloseInterval = .thirtyMinutes
        SettingsStore.spotlightBorderEnabled = false
        SettingsStore.saveFormat = .png
        SettingsStore.rememberLastToolAndStyle = false
        SettingsStore.lastUsedTool = .step
        SettingsStore.lastUsedColorIndex = 4
        SettingsStore.lastUsedSizeIndex = 1
        SettingsStore.lastUsedTextSize = 63
        SettingsStore.lastUsedStepSizeIndex = 1
        SettingsStore.rememberAspectRatio = true
        KeyboardShortcuts.setShortcut(.init(carbonKeyCode: 3, carbonModifiers: 512), for: .captureLastRegion)

        let saved = SettingsBackup.currentSnapshot()

        // Scramble everything, as an import onto a machine with different settings would find.
        SettingsStore.revealInFinderAfterSave = true
        SettingsStore.closeEditorAfterCopy = false
        SettingsStore.closeEditorAfterSave = true
        SettingsStore.editorIdleCloseInterval = .never
        SettingsStore.spotlightBorderEnabled = true
        SettingsStore.saveFormat = .heic
        SettingsStore.rememberLastToolAndStyle = true
        SettingsStore.lastUsedTool = .text
        SettingsStore.lastUsedColorIndex = 0
        SettingsStore.lastUsedSizeIndex = 0
        SettingsStore.lastUsedTextSize = 10
        SettingsStore.lastUsedStepSizeIndex = 0
        SettingsStore.rememberAspectRatio = false
        KeyboardShortcuts.setShortcut(nil, for: .captureLastRegion)

        SettingsBackup.apply(saved)

        XCTAssertEqual(SettingsBackup.currentSnapshot(), saved, "re-reading after apply must match what was saved")
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: .captureLastRegion), .init(carbonKeyCode: 3, carbonModifiers: 512))
    }

    // MARK: - Entitlement isolation

    /// `apply(_:)` must never write to either entitlement-cache key
    /// (`OriginalPurchase`/`ProEntitlement`'s own `cacheKey`s) — a restored settings file must never
    /// grant entitlement, per issue #297's own "Done when". Both keys are pinned to a known
    /// sentinel first, so a silent overwrite with the *same* value couldn't hide as "unchanged".
    func testApplyNeverTouchesEntitlementState() {
        protectEverything()
        defaults.set(Self.entitlementKeys[0], true)
        defaults.set(Self.entitlementKeys[1], true)

        SettingsBackup.apply(SettingsBackup.currentSnapshot())

        for key in Self.entitlementKeys {
            XCTAssertEqual(
                UserDefaults.standard.object(forKey: key) as? Bool, true,
                "\(key) must be untouched by apply(_:)"
            )
        }
    }
}
