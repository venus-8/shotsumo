import Foundation

/// The pure model behind exporting and restoring preferences (issue #297): every field is a plain
/// value, encoding is `Codable` + `JSONEncoder`, and nothing here touches `SettingsStore`,
/// `KeyboardShortcuts`, `NSSavePanel`/`NSOpenPanel`, or the filesystem — that glue is
/// `SettingsBackup.swift`, the thin AppKit layer above this. Same split as
/// `EditorIdleTimeoutPolicy`/`EditorWindowController`: the decision (or here, the format) lives in
/// a type a unit test can drive with plain values, and the side effects live one layer up.
///
/// **Deliberately excluded**, per issue #297's own scope: `SettingsStore.outputFolder` (a
/// security-scoped bookmark, not a portable value — see this file's own header comment on why a
/// bookmark cannot travel to a second Mac or even outlive the grant that minted it), any purchase
/// or entitlement state (`Sources/Purchase`, asked through `AccessGate` — a restored file must
/// never grant entitlement), and the last-captured region (`LastRegionStore`, session-only by
/// design).
struct SettingsSnapshot: Codable, Equatable {
    /// The schema version this build writes, and the newest one it understands reading. Bump this
    /// whenever a field is added, renamed, or reinterpreted — see `decode(from:)` for what happens
    /// on each side of a mismatch.
    ///
    /// `2` adds `rememberAspectRatio`. Bumping is safe in the direction that matters: `decode`
    /// refuses only files *newer* than this number, so every schema-1 file this app has ever
    /// written still imports (that field alone is decoded with `decodeIfPresent`, see
    /// `init(from:)`). What the bump buys is the other direction — a file exported here is refused
    /// by an older build with "update ShotSumo" rather than silently losing the field.
    static let currentSchemaVersion = 2

    /// JSON has no comments, so this is the one place the exclusions above actually reach a human
    /// who opens the exported file directly — a year from now, or after a reinstall gone sideways.
    /// Fixed text, not user data: every snapshot this build encodes carries exactly this string, and
    /// `init(from:)` below never reads the encoded key back out of the file at all — a hand-edited,
    /// wrong-typed, or entirely absent one can't affect a decode or fail it, which is also why this
    /// isn't a stored `var` compared by `==`: there is nothing to compare, only a constant this type
    /// always agrees with itself about.
    ///
    /// Encoded under the JSON key `$comment`, not `note` — see `CodingKeys` below for why.
    static let note = "This file does not include your save folder or purchase status — after " +
        "importing, choose your save folder again in Preferences."

    /// The schema version the file was written under. Not necessarily `currentSchemaVersion` once
    /// a second version exists — `decode(from:)` accepts anything up to `currentSchemaVersion` and
    /// this is what a caller could branch a migration on, though there is nothing to migrate yet
    /// (see that method's comment).
    let schemaVersion: Int

    // MARK: SettingsStore fields — see that file for what each one means; this is a flat mirror,
    // not a re-derivation, so a rename there is a compile error here rather than a silent drift.

    var revealInFinderAfterSave: Bool
    var closeEditorAfterCopy: Bool
    var closeEditorAfterSave: Bool
    /// `SettingsStore.EditorIdleCloseInterval.rawValue` (minutes; `0` is `.never`).
    var editorIdleCloseIntervalMinutes: Int
    var spotlightBorderEnabled: Bool
    /// `SettingsStore.ImageFormat.rawValue` ("png" / "avif" / "heic").
    var saveFormat: String
    var rememberLastToolAndStyle: Bool
    /// `Tool.rawValue`.
    var lastUsedTool: Int
    var lastUsedColorIndex: Int
    var lastUsedSizeIndex: Int
    var lastUsedTextSize: Double
    var lastUsedStepSizeIndex: Int
    var rememberAspectRatio: Bool

    /// The capture hotkeys (`Shortcuts.swift`'s `KeyboardShortcuts.Name`s), keyed by
    /// `Name.rawValue`. A name absent from this dictionary means unbound — the same meaning
    /// `KeyboardShortcuts.getShortcut(for:)` returning `nil` already carries, so "never set" and
    /// "deliberately cleared" both just omit the key rather than needing a sentinel.
    var hotkeys: [String: HotkeyShortcut]

    /// Mirrors `KeyboardShortcuts.Shortcut`'s own two low-level fields exactly — see that type,
    /// which is itself `Codable`. Re-declared here rather than reused directly so this file stays
    /// free of the `KeyboardShortcuts` import (and everything upstream of it — `AppKit`, `Carbon`)
    /// that the package's `Shortcut` carries; `SettingsBackup` converts at the boundary.
    struct HotkeyShortcut: Codable, Equatable {
        let carbonKeyCode: Int
        let carbonModifiers: Int
    }

    init(
        schemaVersion: Int = SettingsSnapshot.currentSchemaVersion,
        revealInFinderAfterSave: Bool,
        closeEditorAfterCopy: Bool,
        closeEditorAfterSave: Bool,
        editorIdleCloseIntervalMinutes: Int,
        spotlightBorderEnabled: Bool,
        saveFormat: String,
        rememberLastToolAndStyle: Bool,
        lastUsedTool: Int,
        lastUsedColorIndex: Int,
        lastUsedSizeIndex: Int,
        lastUsedTextSize: Double,
        lastUsedStepSizeIndex: Int,
        rememberAspectRatio: Bool,
        hotkeys: [String: HotkeyShortcut]
    ) {
        self.schemaVersion = schemaVersion
        self.revealInFinderAfterSave = revealInFinderAfterSave
        self.closeEditorAfterCopy = closeEditorAfterCopy
        self.closeEditorAfterSave = closeEditorAfterSave
        self.editorIdleCloseIntervalMinutes = editorIdleCloseIntervalMinutes
        self.spotlightBorderEnabled = spotlightBorderEnabled
        self.saveFormat = saveFormat
        self.rememberLastToolAndStyle = rememberLastToolAndStyle
        self.lastUsedTool = lastUsedTool
        self.lastUsedColorIndex = lastUsedColorIndex
        self.lastUsedSizeIndex = lastUsedSizeIndex
        self.lastUsedTextSize = lastUsedTextSize
        self.lastUsedStepSizeIndex = lastUsedStepSizeIndex
        self.rememberAspectRatio = rememberAspectRatio
        self.hotkeys = hotkeys
    }

    /// `note` is deliberately absent from this list on the *decoding* side — see `init(from:)`,
    /// which never asks its container for that key at all. It is still declared here so
    /// `encode(to:)` (below) has a key to write it under — as `"$comment"`, not `"note"`:
    /// `JSONEncoder`'s `.sortedKeys` orders keys by code point, and `$` (U+0024) sorts before every
    /// letter, so this is the one encoded key guaranteed to land first regardless of what else this
    /// type ever grows. It also isn't a made-up name: `$comment` is JSON Schema's own convention for
    /// a string carrying a note to a human reader that implementations are required to ignore —
    /// exactly this field's contract — so don't "tidy" this back to `"note"`.
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, revealInFinderAfterSave, closeEditorAfterCopy, closeEditorAfterSave,
             editorIdleCloseIntervalMinutes, spotlightBorderEnabled, saveFormat,
             rememberLastToolAndStyle, lastUsedTool, lastUsedColorIndex, lastUsedSizeIndex,
             lastUsedTextSize, lastUsedStepSizeIndex, rememberAspectRatio, hotkeys
        case note = "$comment"
    }

    /// Hand-written rather than synthesized, for exactly one reason: `note` must never be read
    /// back. A synthesized `init(from:)` would decode it into some stored property, which then has
    /// to be excluded from `Equatable` by hand anyway — writing this out directly means the
    /// exclusion is "the key is never looked up", not "the value is looked up and then ignored",
    /// which is the stronger guarantee issue #297's follow-up asks for (never fails on it being
    /// absent, wrong-typed, or edited, because nothing here can even observe that it was).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        revealInFinderAfterSave = try container.decode(Bool.self, forKey: .revealInFinderAfterSave)
        closeEditorAfterCopy = try container.decode(Bool.self, forKey: .closeEditorAfterCopy)
        closeEditorAfterSave = try container.decode(Bool.self, forKey: .closeEditorAfterSave)
        editorIdleCloseIntervalMinutes = try container.decode(Int.self, forKey: .editorIdleCloseIntervalMinutes)
        spotlightBorderEnabled = try container.decode(Bool.self, forKey: .spotlightBorderEnabled)
        saveFormat = try container.decode(String.self, forKey: .saveFormat)
        rememberLastToolAndStyle = try container.decode(Bool.self, forKey: .rememberLastToolAndStyle)
        lastUsedTool = try container.decode(Int.self, forKey: .lastUsedTool)
        lastUsedColorIndex = try container.decode(Int.self, forKey: .lastUsedColorIndex)
        lastUsedSizeIndex = try container.decode(Int.self, forKey: .lastUsedSizeIndex)
        lastUsedTextSize = try container.decode(Double.self, forKey: .lastUsedTextSize)
        lastUsedStepSizeIndex = try container.decode(Int.self, forKey: .lastUsedStepSizeIndex)
        // `decodeIfPresent`, alone among these fields: `rememberAspectRatio` was added after the
        // first build that could export a settings file, so a snapshot written by that build has
        // no such key and a plain `decode` would fail the whole import on its absence. `false` is
        // the store's own default, so an older file restores to "each capture starts free" — the
        // behaviour that build had, since it had no lock-carrying to remember in the first place.
        rememberAspectRatio = try container.decodeIfPresent(Bool.self, forKey: .rememberAspectRatio) ?? false
        hotkeys = try container.decode([String: HotkeyShortcut].self, forKey: .hotkeys)
        // `.note` is never looked up here — see this type's own `note` doc comment.
    }

    /// Hand-written to match `init(from:)` — `note` is written on every encode (always
    /// `Self.note`, the current build's text, regardless of what a decoded instance's `note` *was*
    /// before re-encoding, since there is no stored `note` to have carried one).
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(Self.note, forKey: .note)
        try container.encode(revealInFinderAfterSave, forKey: .revealInFinderAfterSave)
        try container.encode(closeEditorAfterCopy, forKey: .closeEditorAfterCopy)
        try container.encode(closeEditorAfterSave, forKey: .closeEditorAfterSave)
        try container.encode(editorIdleCloseIntervalMinutes, forKey: .editorIdleCloseIntervalMinutes)
        try container.encode(spotlightBorderEnabled, forKey: .spotlightBorderEnabled)
        try container.encode(saveFormat, forKey: .saveFormat)
        try container.encode(rememberLastToolAndStyle, forKey: .rememberLastToolAndStyle)
        try container.encode(lastUsedTool, forKey: .lastUsedTool)
        try container.encode(lastUsedColorIndex, forKey: .lastUsedColorIndex)
        try container.encode(lastUsedSizeIndex, forKey: .lastUsedSizeIndex)
        try container.encode(lastUsedTextSize, forKey: .lastUsedTextSize)
        try container.encode(lastUsedStepSizeIndex, forKey: .lastUsedStepSizeIndex)
        try container.encode(rememberAspectRatio, forKey: .rememberAspectRatio)
        try container.encode(hotkeys, forKey: .hotkeys)
    }

    /// Refuses a schema version newer than this build understands, naming both numbers so the
    /// message is actionable ("update ShotSumo" rather than a bare parse failure).
    enum SchemaError: Error, LocalizedError, Equatable {
        case newerThanSupported(fileVersion: Int, supportedVersion: Int)

        var errorDescription: String? {
            switch self {
            case .newerThanSupported(let fileVersion, let supportedVersion):
                return "This settings file was exported by a newer version of ShotSumo " +
                    "(schema \(fileVersion)) and can't be read by this version " +
                    "(supports up to schema \(supportedVersion)). Update ShotSumo and try again."
            }
        }
    }

    /// Just the one field `decode(from:)` needs to see before it commits to decoding the rest —
    /// reading `schemaVersion` through the full `SettingsSnapshot` type would risk exactly the
    /// half-applied outcome issue #297 rules out: a newer schema that happens to still satisfy
    /// every field this build's `Codable` conformance requires would decode "successfully" and
    /// silently drop whatever the new version added. Checking the version first, on its own,
    /// means a newer file is refused before any of its other fields are ever looked at.
    private struct VersionProbe: Codable {
        let schemaVersion: Int
    }

    /// Decodes and validates a settings file in one step: newer than `currentSchemaVersion` throws
    /// `SchemaError.newerThanSupported` before touching any other field; anything else throws
    /// whatever `JSONDecoder` throws (malformed JSON, a field of the wrong type). Either way,
    /// nothing is partially decoded — the caller gets a complete `SettingsSnapshot` or an `Error`,
    /// never something in between.
    ///
    /// **Older or equal schema versions today:** schema `1` files are read by decoding them
    /// against today's shape, which works because the one field schema `2` added is the one field
    /// `init(from:)` decodes with `decodeIfPresent` — it defaults, everything else is still
    /// non-optional and a file missing any of *those* fails here rather than filling the gap with
    /// a silent default. That is a migration cheap enough to live in the decoder; a real one — a
    /// field that has to be *derived* from what an older file does carry — slots in right here:
    /// branch on `probe.schemaVersion < currentSchemaVersion` and upgrade the decoded value before
    /// returning.
    static func decode(from data: Data) throws -> SettingsSnapshot {
        let decoder = JSONDecoder()
        let probe = try decoder.decode(VersionProbe.self, from: data)
        guard probe.schemaVersion <= currentSchemaVersion else {
            throw SchemaError.newerThanSupported(
                fileVersion: probe.schemaVersion,
                supportedVersion: currentSchemaVersion
            )
        }
        return try decoder.decode(SettingsSnapshot.self, from: data)
    }

    /// `Codable` + `JSONEncoder(.prettyPrinted, .sortedKeys)` — native, diffable, hand-editable,
    /// per issue #297's rejection of a third-party TOML coder for a convenience feature.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// `ShotSumo-settings-yyyy-MM-dd.json`, matching issue #297's own naming — `date` is injected
    /// (default `Date()`) the same way `SettingsStore.makeFilename` injects its own, so a test can
    /// assert the exact string without a real clock in sight.
    static func suggestedFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "ShotSumo-settings-\(formatter.string(from: date)).json"
    }
}
