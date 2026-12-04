import XCTest

@testable import ShotSumo

/// `SettingsSnapshot` — the pure model behind settings export/import (issue #297): encoding,
/// decoding and the schema-version refusal, asserted with plain in-memory `Data`. No panel, no
/// filesystem, no `SettingsStore`/`KeyboardShortcuts` in sight — that glue is
/// `SettingsBackupTests.swift`, matching the same pure/thin split
/// `EditorIdleTimeoutPolicyTests`/`EditorWindowController` already draw.
final class SettingsSnapshotTests: XCTestCase {
    private func makeSnapshot(schemaVersion: Int = SettingsSnapshot.currentSchemaVersion) -> SettingsSnapshot {
        SettingsSnapshot(
            schemaVersion: schemaVersion,
            revealInFinderAfterSave: false,
            closeEditorAfterCopy: true,
            closeEditorAfterSave: false,
            editorIdleCloseIntervalMinutes: 30,
            spotlightBorderEnabled: false,
            saveFormat: "heic",
            rememberLastToolAndStyle: false,
            lastUsedTool: 5,
            lastUsedColorIndex: 2,
            lastUsedSizeIndex: 0,
            lastUsedTextSize: 27.5,
            lastUsedStepSizeIndex: 2,
            rememberAspectRatio: true,
            hotkeys: [
                "captureRegion": .init(carbonKeyCode: 45, carbonModifiers: 4352),
                "captureLastRegion": .init(carbonKeyCode: 0, carbonModifiers: 0),
            ]
        )
    }

    // MARK: - Round trip

    /// Every field survives `encoded()` → `decode(from:)` unchanged, including a value for every
    /// hotkey and one whose dictionary is empty (no hotkey bound at all) — the round trip issue
    /// #297's "Done when" asks for.
    func testEncodeThenDecodeRoundTripsEveryField() throws {
        let snapshot = makeSnapshot()
        let data = try snapshot.encoded()
        let decoded = try SettingsSnapshot.decode(from: data)
        XCTAssertEqual(decoded, snapshot)

        var noHotkeys = makeSnapshot()
        noHotkeys.hotkeys = [:]
        let noHotkeysData = try noHotkeys.encoded()
        XCTAssertEqual(try SettingsSnapshot.decode(from: noHotkeysData), noHotkeys, "an empty hotkeys dictionary round-trips too")
    }

    /// A fresh snapshot is always stamped with `currentSchemaVersion` unless the caller overrides
    /// it — the only path production code (`SettingsBackup.currentSnapshot()`) actually uses.
    func testFreshSnapshotCarriesTheCurrentSchemaVersion() {
        XCTAssertEqual(makeSnapshot(schemaVersion: SettingsSnapshot.currentSchemaVersion).schemaVersion, SettingsSnapshot.currentSchemaVersion)
    }

    /// The written JSON is human-readable and stable-keyed — `.prettyPrinted` and `.sortedKeys`,
    /// per issue #297's rejection of a third-party TOML coder ("diffable, hand-editable, costs
    /// nothing"). Asserted structurally (multi-line, keys in ascending order) rather than against a
    /// literal byte string, which would break on every unrelated field added later.
    func testEncodedFormIsPrettyPrintedAndSortedKeys() throws {
        let data = try makeSnapshot().encoded()
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\n"), "pretty-printed JSON spans multiple lines")

        // `closeEditorAfterCopy` sorts before `closeEditorAfterSave`, which sorts before
        // `editorIdleCloseIntervalMinutes` — three real top-level keys in this snapshot, checked in
        // the order `.sortedKeys` must produce them.
        let copyRange = try XCTUnwrap(text.range(of: "\"closeEditorAfterCopy\""))
        let saveRange = try XCTUnwrap(text.range(of: "\"closeEditorAfterSave\""))
        let idleRange = try XCTUnwrap(text.range(of: "\"editorIdleCloseIntervalMinutes\""))
        XCTAssertTrue(copyRange.lowerBound < saveRange.lowerBound)
        XCTAssertTrue(saveRange.lowerBound < idleRange.lowerBound)
    }

    // MARK: - Schema version refusal

    /// A file whose `schemaVersion` is one newer than this build understands is refused with
    /// `SchemaError.newerThanSupported`, naming both numbers — before any of its other fields are
    /// ever decoded. This is the "Done when" refusal, asserted against hand-built JSON rather than
    /// a real export, since there is no newer build to have produced one.
    func testNewerSchemaVersionIsRefusedWithBothVersionNumbersNamed() throws {
        let newerVersion = SettingsSnapshot.currentSchemaVersion + 1
        var snapshot = makeSnapshot(schemaVersion: newerVersion)
        // A field a hypothetical newer schema might have repurposed — irrelevant here, since the
        // refusal must happen before this value (or any other) is ever looked at.
        snapshot.saveFormat = "webp-from-the-future"
        let data = try snapshot.encoded()

        XCTAssertThrowsError(try SettingsSnapshot.decode(from: data)) { error in
            guard let schemaError = error as? SettingsSnapshot.SchemaError else {
                return XCTFail("expected SchemaError, got \(error)")
            }
            XCTAssertEqual(schemaError, .newerThanSupported(fileVersion: newerVersion, supportedVersion: SettingsSnapshot.currentSchemaVersion))
            let message = schemaError.errorDescription ?? ""
            XCTAssertTrue(message.contains("\(newerVersion)"), "the message names the file's version")
            XCTAssertTrue(message.contains("\(SettingsSnapshot.currentSchemaVersion)"), "the message names the supported version")
        }
    }

    /// The current schema version, and anything lower, decode normally — `decode(from:)` refuses
    /// only what is *newer* than this build. Schema `0` is hand-built to stand in for "older than
    /// anything shipped"; schema `1` is the version that really did ship before
    /// `rememberAspectRatio` existed.
    func testCurrentAndOlderSchemaVersionsDecodeNormally() throws {
        for version in [0, 1, SettingsSnapshot.currentSchemaVersion] {
            let snapshot = makeSnapshot(schemaVersion: version)
            let data = try snapshot.encoded()
            XCTAssertEqual(try SettingsSnapshot.decode(from: data), snapshot, "schema \(version) must decode")
        }
    }

    /// A real schema-1 file — one written before `rememberAspectRatio` existed, so the key is
    /// simply absent — must still import rather than failing the whole restore on one missing
    /// field. It comes back `false`, which is the store's own default and the behaviour that build
    /// had: it could not carry a ratio lock between captures in the first place.
    func testASchemaOneFileWithoutTheAspectRatioKeyStillDecodes() throws {
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: makeSnapshot().encoded()) as? [String: Any]
        )
        object["schemaVersion"] = 1
        object.removeValue(forKey: "rememberAspectRatio")

        let decoded = try SettingsSnapshot.decode(from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.rememberAspectRatio, false, "an absent key restores to the store's own default")
        XCTAssertEqual(decoded.lastUsedStepSizeIndex, 2, "every other field is unaffected")
    }

    /// Malformed JSON (not a version problem at all — the file isn't a settings export in the
    /// first place) throws a decoding error, not `SchemaError` — the two failure shapes must stay
    /// distinguishable so `SettingsBackup.presentImportPanel()` can show the right message for
    /// each.
    func testMalformedJSONThrowsADecodingErrorNotASchemaError() {
        let garbage = Data("not json at all".utf8)
        XCTAssertThrowsError(try SettingsSnapshot.decode(from: garbage)) { error in
            XCTAssertNil(error as? SettingsSnapshot.SchemaError, "garbage input is not a schema-version problem")
        }
    }

    // MARK: - The human-readable note

    /// Extracts the first key of a pretty-printed JSON object's top level — the thing
    /// `testEncodedFormCarriesAHumanReadableNoteAboutTheSaveFolder` actually needs to check, since a
    /// future change to the encoder's options could silently move `$comment` away from the front
    /// without breaking a plain "does this key exist somewhere" assertion.
    private func firstKey(inPrettyPrintedJSON text: String) throws -> String {
        let openBrace = try XCTUnwrap(text.firstIndex(of: "{"), "expected a JSON object")
        let afterBrace = text[text.index(after: openBrace)...]
        let firstQuote = try XCTUnwrap(afterBrace.firstIndex(of: "\""), "expected a quoted key")
        let afterQuote = afterBrace[afterBrace.index(after: firstQuote)...]
        let secondQuote = try XCTUnwrap(afterQuote.firstIndex(of: "\""), "expected a closing quote")
        return String(afterQuote[..<secondQuote])
    }

    /// JSON has no comments, so the encoded file carries a `$comment` key — one plain sentence for
    /// a human who opens it directly, naming the save folder specifically (the one exclusion that
    /// actually surprises someone on import, per this issue's own follow-up). `$comment` is JSON
    /// Schema's own name for exactly this — a human-readable note implementations must ignore — and
    /// `$` (U+0024) sorting before every letter is what keeps `.sortedKeys` from burying it: this is
    /// checked as the object's literal *first* key, not merely as "the key exists somewhere".
    func testEncodedFormCarriesAHumanReadableNoteAboutTheSaveFolderAsTheFirstKey() throws {
        let data = try makeSnapshot().encoded()
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(try firstKey(inPrettyPrintedJSON: text), "$comment", "$comment must be the first key .sortedKeys produces")
        XCTAssertTrue(text.contains("save folder"), "the note names the save folder specifically")
    }

    /// `init(from:)` never looks the `$comment` key up at all, so decoding must be provably
    /// unaffected by whatever is sitting under it: a hand-edited sentence, a value of the wrong JSON
    /// type, and the key removed outright all decode to the exact same snapshot the well-formed
    /// original does — none of the three throws, and none of them changes a single other field.
    func testDecodeIgnoresTheNoteEntirelyRegardlessOfItsContent() throws {
        let snapshot = makeSnapshot()
        let wellFormed = try SettingsSnapshot.decode(from: snapshot.encoded())

        func decodedAfterEditingNote(_ edit: (inout [String: Any]) -> Void) throws -> SettingsSnapshot {
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: snapshot.encoded()) as? [String: Any]
            )
            var edited = object
            edit(&edited)
            let data = try JSONSerialization.data(withJSONObject: edited)
            return try SettingsSnapshot.decode(from: data)
        }

        let edited = try decodedAfterEditingNote { $0["$comment"] = "someone typed complete nonsense here" }
        XCTAssertEqual(edited, wellFormed, "a hand-edited note must not affect the decoded value")

        let wrongType = try decodedAfterEditingNote { $0["$comment"] = 12345 }
        XCTAssertEqual(wrongType, wellFormed, "a note of the wrong JSON type must not affect the decoded value or throw")

        let missing = try decodedAfterEditingNote { $0.removeValue(forKey: "$comment") }
        XCTAssertEqual(missing, wellFormed, "an absent note must not affect the decoded value or throw")
    }

    // MARK: - Filename

    /// `ShotSumo-settings-yyyy-MM-dd.json`, per issue #297's own naming — asserted against a fixed
    /// instant, the same `Date(timeIntervalSince1970: 0)` convention
    /// `SettingsStoreTests.testMakeFilenameIsTimestampedAndShellSafe` uses for `makeFilename`.
    func testSuggestedFilenameMatchesTheIssuesNamingScheme() {
        XCTAssertEqual(
            SettingsSnapshot.suggestedFilename(date: Date(timeIntervalSince1970: 0)),
            "ShotSumo-settings-1970-01-01.json"
        )
    }
}
