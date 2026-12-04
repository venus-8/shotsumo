import CoreGraphics
import Foundation
import os

/// User preferences persisted in `UserDefaults`: the output folder and image format for auto-save.
/// (The capture hotkey is persisted separately by the KeyboardShortcuts package.)
enum SettingsStore {
    private static let log = Logger(subsystem: "app.shotsumo", category: "settings")

    // `outputFolderPath` (a plain path string) was the pre-sandbox format. Under App Sandbox a
    // raw path grants no access after relaunch, so it has been replaced by a security-scoped
    // bookmark below. No migration: a plain path cannot be turned into a bookmark without the
    // access the sandbox is specifically designed to withhold, and the app has never shipped, so
    // there is no installed base whose grant is worth preserving. The old key is simply never
    // read again; UserDefaults tolerates the orphaned entry.
    private static let outputFolderBookmarkKey = "outputFolderBookmark"
    private static let revealInFinderAfterSaveKey = "revealInFinderAfterSave"
    private static let closeEditorAfterCopyKey = "closeEditorAfterCopy"
    private static let closeEditorAfterSaveKey = "closeEditorAfterSave"
    // Idle auto-close (issue #283) — see `EditorIdleCloseInterval` and `editorIdleCloseInterval`
    // below, stored as the enum's raw `Int` (minutes; `0` is `.never`).
    private static let editorIdleCloseIntervalKey = "editorIdleCloseInterval"
    private static let spotlightBorderEnabledKey = "spotlightBorderEnabled"
    // `isPro` used to be a writable key here, and later a read-only accessor forwarding to
    // `ProEntitlement`. Both are gone: entitlement is derived state that lives in
    // `Sources/Purchase` and is asked through `AccessGate`, so nothing about it belongs in the
    // settings store. The old `"isPro"` key is deliberately never read again (same treatment as
    // `outputFolderPath` above): a bool left over from pre-purchase testing must not be mistaken
    // for an entitlement.
    private static let saveFormatKey = "saveFormat"
    // `watermarkEnabled`/`watermarkCorner`/`watermarkOpacity` and the `WatermarkCorner` enum were
    // deleted with the watermark feature itself (issue #206) — it was never the paywall and the
    // 2.0 monetisation model (trial → subscription for the whole app) has no use for one. The
    // three `UserDefaults` keys ("watermarkEnabled", "watermarkCorner", "watermarkOpacity") are
    // simply never read again, same treatment as `outputFolderPath` and the old writable `"isPro"`
    // key above: nothing migrates them, and UserDefaults tolerates the orphaned entries.
    // Last used tool/colour/size (issue #203) — see `rememberLastToolAndStyle`, `lastUsedTool`,
    // `lastUsedColorIndex` and `lastUsedSizeIndex` below.
    private static let rememberLastToolAndStyleKey = "rememberLastToolAndStyle"
    private static let lastUsedToolKey = "lastUsedTool"
    private static let lastUsedColorIndexKey = "lastUsedColorIndex"
    private static let lastUsedSizeIndexKey = "lastUsedSizeIndex"
    // Continuous text size (issue #280) — see `lastUsedTextSize` below.
    private static let lastUsedTextSizeKey = "lastUsedTextSize"
    // The step tool's own remembered badge size (issue #277, remaining half) — see
    // `lastUsedStepSizeIndex` below.
    private static let lastUsedStepSizeIndexKey = "lastUsedStepSizeIndex"
    // Whether the capture overlay's aspect-ratio lock survives into the next capture — see
    // `rememberAspectRatio` below.
    private static let rememberAspectRatioKey = "rememberAspectRatio"

    #if DEBUG
    /// In-process test hook: redirects auto-save to a directory the test owns (issue #120,
    /// reshaped by #157). Set only by `Sources/UnitTests/EditorExportTests.swift`, which runs
    /// inside the app and can therefore assign it directly — there is no launch argument for it
    /// any more. (`--uitest-output-folder` existed while the save scenario was an XCUITest, where
    /// the value had to cross a process boundary; that scenario and that flag are both gone.)
    ///
    /// **Not persisted**, unlike `outputFolder`'s bookmark, and that is the whole point. The
    /// original hook called `outputFolder`'s setter, which writes into `UserDefaults.standard` —
    /// the same preference store the shipping app uses. Running the tests on a machine that also
    /// runs ShotSumo normally would silently replace the chosen auto-save folder, and deleting the
    /// test's directory in teardown would then leave the stored bookmark unresolvable. An
    /// in-memory-only override sidesteps both: nothing here ever touches disk.
    ///
    /// A plain `URL` is enough — no bookmark to mint and no `startAccessingSecurityScopedResource()`
    /// call — because the directory is one the test process can already reach (today, the app's own
    /// container temporary directory). Consulted first by both `outputFolder` and
    /// `resolvedOutputFolder` below; `nil` (the default) leaves normal bookmark resolution
    /// untouched. Compiled out of Release entirely — same treatment as `AppDelegate`'s `--uitest-*`
    /// hooks.
    ///
    /// `nonisolated(unsafe)`: Swift 6 flags any stored global as unsafe shared mutable state, but
    /// this one is only ever written from the unit suite's `setUp`/`tearDown`, on the main actor,
    /// with tests running one at a time. There is no concurrent writer to race.
    nonisolated(unsafe) static var testOutputFolderOverride: URL?
    #endif

    /// Which image format an auto-save writes (issue #176).
    ///
    /// Each case carries everything an export needs — the ImageIO destination type identifier, the
    /// file extension, and the name and one-line summary shown in Preferences — so a fourth format
    /// would be a case here and nothing else. The `String` raw value is what lands in
    /// `UserDefaults`, and an unrecognised one falls back to `.png` — see `saveFormat` below —
    /// rather than trapping.
    ///
    /// **Why exactly these three.** `CGImageDestinationCopyTypeIdentifiers()` on macOS 26 lists
    /// `public.png`, `public.jpeg`, `public.heic` and `public.avif` as writable but **not**
    /// `org.webmproject.webp` — so WebP would mean bundling an encoder, a dependency this app does
    /// not take for a convenience feature. JPEG is left out for the opposite kind of reason: it is
    /// available, but its artefacts land hardest on text and flat UI colour, which is all a
    /// screenshot is.
    enum ImageFormat: String, CaseIterable, Sendable {
        case png
        case avif
        case heic

        /// ImageIO destination type identifier. Spelled out rather than taken from `UTType`: the
        /// SDK has `UTType.png` and `UTType.heic` but no `UTType.avif`, so one of the three would
        /// be a string literal regardless.
        var typeIdentifier: String {
            switch self {
            case .png: "public.png"
            case .avif: "public.avif"
            case .heic: "public.heic"
            }
        }

        var fileExtension: String {
            switch self {
            case .png: "png"
            case .avif: "avif"
            case .heic: "heic"
            }
        }

        /// Name shown in Preferences — the one people know the format by, so uppercase.
        var displayName: String {
            switch self {
            case .png: "PNG"
            case .avif: "AVIF"
            case .heic: "HEIC"
            }
        }

        /// What choosing this actually means, as one footnote line under the Preferences row.
        var summary: String {
            switch self {
            case .png: "Opens anywhere. Biggest files."
            case .avif: "Much smaller. Opens in any browser."
            case .heic: "Much smaller. Native to Apple apps."
            }
        }

        /// Whether the encoder reproduces the capture exactly. Only PNG does — AVIF and HEIC go
        /// through a lossy codec at `Exporter.lossyQuality`, which is where the measurement behind
        /// that value is written down.
        var isLossless: Bool { self == .png }
    }

    /// The user's chosen auto-save folder, or `nil` when nothing has been chosen yet, or a chosen
    /// folder's bookmark no longer resolves (issue #166: there is no default location any more —
    /// see `resolvedOutputFolder` for the resolution that tells those two `nil` causes apart, which
    /// is what a caller deciding whether to re-prompt actually needs). Resolved from a
    /// security-scoped bookmark rather than a plain path — the sandbox grants no access to an
    /// arbitrary user-picked folder unless the `NSOpenPanel` grant is persisted this way, resolved
    /// fresh, and bracketed with `start/stopAccessingSecurityScopedResource()` around the actual
    /// file I/O (see `resolvedOutputFolder` / `OutputFolder.withAccess`, used by `Exporter.save`
    /// via `EditorWindowController`). This getter itself never starts scoped access — it only
    /// reads the URL for display (`PreferencesView`'s folder label) or as an `NSOpenPanel` hint
    /// (`OutputFolderPicker`), neither of which touches the filesystem.
    static var outputFolder: URL? {
        get {
            #if DEBUG
            if let override = testOutputFolderOverride { return override }
            #endif
            if case .resolved(let url) = resolveOutputFolderBookmark() { return url }
            return nil
        }
        set {
            guard let newValue else {
                // Not exercised by any call site today — every setter call hands over a folder the
                // user just picked — but a `URL?` property needs a defined `nil` write, and clearing
                // the bookmark is the only sound meaning: leaving the old one in place would make
                // `outputFolder = nil` a silent no-op instead of "forget the chosen folder."
                UserDefaults.standard.removeObject(forKey: outputFolderBookmarkKey)
                return
            }
            do {
                let bookmark = try newValue.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                UserDefaults.standard.set(bookmark, forKey: outputFolderBookmarkKey)
            } catch {
                // Nothing is persisted when this throws: the folder is not remembered, this getter
                // reads back `nil` on the very next call (there is no in-memory fallback to
                // `newValue`), and `resolvedOutputFolder` reports `.neverChosen` until the user picks
                // again. `newValue.path` embeds the local username, so it is logged private —
                // `error` alone is enough to diagnose a bookmarking failure.
                log.error("failed to bookmark output folder \(newValue.path, privacy: .private): \(error, privacy: .public)")
            }
        }
    }

    /// Outcome of consulting the stored bookmark. Kept as three cases rather than collapsing to a
    /// `URL?` because two very different situations used to share the same `nil` (issue #160,
    /// preserved through the #166 redesign that removed the `~/Downloads` fallback): no bookmark
    /// was ever stored (the user has never picked a folder — the chooser should ask plainly),
    /// versus a bookmark that exists but no longer resolves (the user's chosen folder was deleted,
    /// moved, or is on an unmounted volume — the chooser should say so). Callers that only care
    /// about the URL can still fold `.noBookmark`/`.unresolvable` together; callers presenting the
    /// chooser (`OutputFolderPicker`, via `resolvedOutputFolder`) need to tell them apart to pick
    /// the right message.
    private enum BookmarkResolution {
        case noBookmark
        case resolved(URL)
        case unresolvable
    }

    /// Resolves the stored bookmark, re-minting it if macOS flags it stale (e.g. the folder was
    /// renamed or moved but is still reachable at the resolved location) so later launches don't
    /// pay the same staleness cost. Never throws — every caller treats `.noBookmark`/`.unresolvable`
    /// as "no folder available right now," which as of #166 means presenting the chooser rather
    /// than silently substituting a default.
    private static func resolveOutputFolderBookmark() -> BookmarkResolution {
        guard let data = UserDefaults.standard.data(forKey: outputFolderBookmarkKey) else {
            return .noBookmark
        }
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                // Recreating a bookmark from an already-resolved URL counts as "using" the
                // security-scoped resource, same as reading or writing it — without an active
                // access grant this throws (silently, if swallowed by `try?`) and the bookmark
                // stays stale forever, paying the same staleness cost on every future launch.
                // Do not drop this bracket to "simplify" the re-mint.
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                if let refreshed = try? url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    UserDefaults.standard.set(refreshed, forKey: outputFolderBookmarkKey)
                }
            }
            return .resolved(url)
        } catch {
            log.error("failed to resolve output folder bookmark, will re-prompt: \(error, privacy: .public)")
            return .unresolvable
        }
    }

    /// A save destination bundled with whether reaching it needs security-scoped access —
    /// snapshotted once (see `resolvedOutputFolder`) so a concurrent Preferences change can't
    /// retarget a save already in flight, matching how `EditorWindowController.export` already
    /// snapshots everything else the background export reads.
    struct OutputFolder: Sendable {
        let url: URL
        fileprivate let needsSecurityScope: Bool

        /// Runs `body` with `url`, bracketing `start/stopAccessingSecurityScopedResource()` around
        /// it — balanced, always released via `defer` — only when the folder actually came from a
        /// bookmark. `needsSecurityScope` is false for exactly two kinds of folder, both of which
        /// are already reachable without a bookmark: the `#if DEBUG` test override below, which
        /// points at a directory the test process owns, and `transientOutputFolder(_:)`, which
        /// wraps a URL an `NSOpenPanel` just granted this process. Every other `OutputFolder` is
        /// built from a resolved bookmark (issue #166 removed the only other case, the
        /// `~/Downloads` default, which used to skip this too). This is the one place in the app
        /// that opens or closes a security-scoped access window.
        func withAccess<T>(_ body: (URL) throws -> T) rethrows -> T {
            guard needsSecurityScope else { return try body(url) }
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            return try body(url)
        }
    }

    /// Three-way outcome of resolving a save destination — what a caller about to write (or about
    /// to decide whether it can write) actually needs, as opposed to the plain `outputFolder`
    /// getter above, which is display-only. Issue #166 removed the `~/Downloads` fallback that used
    /// to paper over `.neverChosen`/`.unavailable` with a silent substitute folder; now both cases
    /// mean "there is nothing to save into yet — ask," and callers (`EditorWindowController.export`,
    /// `OutputFolderPicker`) keep them apart only to choose the chooser's wording.
    enum OutputFolderResolution: Sendable {
        /// A folder resolved successfully and is ready to receive a save via `OutputFolder.withAccess`.
        case resolved(OutputFolder)
        /// No folder has ever been chosen (fresh install, or `outputFolder` was explicitly cleared).
        case neverChosen
        /// A folder was chosen before, but its bookmark no longer resolves — deleted, moved, or on
        /// an unmounted volume.
        case unavailable
    }

    /// The output folder plus its access requirement, for a caller about to write to it. Use this
    /// (not the plain `outputFolder` getter) at the point a save is snapshotted.
    static var resolvedOutputFolder: OutputFolderResolution {
        #if DEBUG
        if let override = testOutputFolderOverride {
            return .resolved(transientOutputFolder(override))
        }
        #endif
        switch resolveOutputFolderBookmark() {
        case .resolved(let url):
            return .resolved(OutputFolder(url: url, needsSecurityScope: true))
        case .noBookmark:
            return .neverChosen
        case .unresolvable:
            return .unavailable
        }
    }

    /// An `OutputFolder` for a URL this process can already reach **without** a bookmark, valid for
    /// as long as that grant lasts and never persisted.
    ///
    /// The one production caller is `EditorWindowController.promptForOutputFolderThenSave()`, on the
    /// path where the user has just picked a folder in an `NSOpenPanel` but `outputFolder`'s setter
    /// failed to mint a bookmark for it (it logs and swallows — see its `catch`). Re-resolving then
    /// answers `.neverChosen`, and without this the save the user asked for would be dropped in
    /// silence. The panel's own grant is live for the rest of this process, so the write can still
    /// go ahead against the picked URL; what is lost is only the *memory* of the choice, which the
    /// next save re-asks for. Hence `needsSecurityScope: false` — `start/stopAccessingSecurityScoped
    /// Resource()` brackets a bookmark-derived URL, and this URL is not one.
    ///
    /// This is deliberately the only way to build an `OutputFolder` outside this file:
    /// `needsSecurityScope` stays `fileprivate` so no caller can hand-build one that skips scoped
    /// access for a bookmarked folder, and a named factory with this comment attached is what makes
    /// the exception auditable.
    static func transientOutputFolder(_ url: URL) -> OutputFolder {
        OutputFolder(url: url, needsSecurityScope: false)
    }

    /// When true, open Finder with the saved file selected after a successful save. Default: on.
    static var revealInFinderAfterSave: Bool {
        get {
            // `bool(forKey:)` returns false when the key is absent; treat missing as ON.
            if UserDefaults.standard.object(forKey: revealInFinderAfterSaveKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: revealInFinderAfterSaveKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: revealInFinderAfterSaveKey)
        }
    }

    /// When true, close the editor window automatically after a successful copy. Default: on.
    static var closeEditorAfterCopy: Bool {
        get {
            // `bool(forKey:)` returns false when the key is absent; treat missing as ON.
            if UserDefaults.standard.object(forKey: closeEditorAfterCopyKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: closeEditorAfterCopyKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: closeEditorAfterCopyKey)
        }
    }

    /// When true, close the editor window automatically after a successful save. Default: on.
    static var closeEditorAfterSave: Bool {
        get {
            // `bool(forKey:)` returns false when the key is absent; treat missing as ON.
            if UserDefaults.standard.object(forKey: closeEditorAfterSaveKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: closeEditorAfterSaveKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: closeEditorAfterSaveKey)
        }
    }

    /// How long an editor window may sit idle before it closes itself (issue #283), and the fixed
    /// set of choices Preferences offers. The clock is idle time, not the window's age — see
    /// `EditorIdleTimeoutPolicy` and `EditorWindowController.noteInteraction()`.
    ///
    /// `rawValue` is whole minutes, stored directly in `UserDefaults` as an `Int` rather than
    /// through a `String` raw value the way `ImageFormat` is: `.never` doubling as `0` needs no
    /// second key or sentinel, because no real timeout is ever zero minutes.
    enum EditorIdleCloseInterval: Int, CaseIterable, Sendable {
        case never = 0
        case fiveMinutes = 5
        case fifteenMinutes = 15
        case thirtyMinutes = 30
        case sixtyMinutes = 60

        /// Seconds `EditorIdleTimeoutPolicy` measures against. `nil` for `.never` — the one case
        /// that means "install no timer at all".
        var seconds: TimeInterval? {
            self == .never ? nil : TimeInterval(rawValue * 60)
        }

        var displayName: String {
            switch self {
            case .never: "Never"
            case .fiveMinutes: "5 minutes"
            case .fifteenMinutes: "15 minutes"
            case .thirtyMinutes: "30 minutes"
            case .sixtyMinutes: "60 minutes"
            }
        }
    }

    /// How long an editor window may sit untouched before it closes itself (issue #283). Default:
    /// **15 minutes**, the issue's own proposed default — a fresh install and any value this build
    /// does not recognise (a case removed since, or a hand-edited plist) both fall back to it,
    /// rather than to `.never`, so a corrupt entry degrades to "the feature still runs" instead of
    /// silently disabling it.
    ///
    /// Read fresh by `EditorWindowController.scheduleIdleTimeout()` on every interaction and on
    /// every `UserDefaults.didChangeNotification`, which is what makes a change here take effect on
    /// windows already open rather than only on the next one.
    static var editorIdleCloseInterval: EditorIdleCloseInterval {
        get {
            guard let raw = UserDefaults.standard.object(forKey: editorIdleCloseIntervalKey) as? Int,
                  let interval = EditorIdleCloseInterval(rawValue: raw) else {
                return .fifteenMinutes
            }
            return interval
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: editorIdleCloseIntervalKey)
        }
    }

    /// When true, a newly drawn `SpotlightAnnotation` gets an outline in the toolbar's current
    /// colour and stroke width; when false, the tool goes back to a plain dimmed cutout with no
    /// rim (issue #279 — without one, the cleared region was nearly invisible on a busy or
    /// already-bright capture). Default: **on**.
    ///
    /// Read once, by `CanvasView` at the moment a spotlight is created, and baked into that
    /// annotation's own `showsBorder` — never read again at render/export time. See
    /// `SpotlightAnnotation`'s doc comment for why: this preference must not reach back and redraw
    /// a spotlight already committed to an open capture just because someone flips a switch in
    /// Preferences.
    static var spotlightBorderEnabled: Bool {
        get {
            // `bool(forKey:)` returns false when the key is absent; treat missing as ON.
            if UserDefaults.standard.object(forKey: spotlightBorderEnabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: spotlightBorderEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: spotlightBorderEnabledKey)
        }
    }

    /// The format auto-save writes. Default: **PNG**, reverted from AVIF by issue #344 (the
    /// freemium split), which reverses issue #184's call. #184's reasoning about AVIF's size still
    /// holds — that is not what changed — but AVIF and HEIC are now Pro (`ProFeature
    /// .modernImageFormats`, gated through `EditorAccess`), and a Pro feature cannot also be the
    /// silent default a free install gets on first save. A stored *explicit* choice is still
    /// honoured regardless of who made it or when: this getter only supplies PNG when nothing has
    /// ever been written to `saveFormatKey`. `Exporter.effectiveFormat` is the second half of the
    /// gate — the one that protects a Pro user's stored `.avif`/`.heic` choice from a lapsed
    /// subscription, or a build where the format was free, by falling back to PNG at save time
    /// rather than failing.
    ///
    /// This is a preference and never a per-save prompt: ⌘S stays one keystroke (issue #176). ⌘C
    /// ignores it entirely — see `Exporter.copyToPasteboard` for why the pasteboard is always PNG.
    static var saveFormat: ImageFormat {
        get {
            if let raw = UserDefaults.standard.string(forKey: saveFormatKey),
               let format = ImageFormat(rawValue: raw) {
                return format
            }
            return .png
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: saveFormatKey)
        }
    }

    /// When true, a newly opened editor window starts from the last used tool, colour and
    /// stroke/type size instead of the fixed defaults, and every toolbar change while an editor is
    /// open keeps that memory current (issue #203). Turning it off does both: the *next* editor
    /// opens back on the fixed defaults (`.rectangle`, red, medium), and nothing already open keeps
    /// recording — `EditorToolbar`'s tap handlers check this flag before writing
    /// `lastUsedTool`/`lastUsedColorIndex`/`lastUsedSizeIndex`. Default: **on** — the friction this
    /// exists to remove is the common case; the toggle is for someone who deliberately wants a clean
    /// slate every time.
    static var rememberLastToolAndStyle: Bool {
        get {
            // `bool(forKey:)` returns false when the key is absent; treat missing as ON.
            if UserDefaults.standard.object(forKey: rememberLastToolAndStyleKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: rememberLastToolAndStyleKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: rememberLastToolAndStyleKey)
        }
    }

    /// When true, the capture overlay's aspect-ratio lock (`AspectRatioLockStore`) is carried into
    /// the next capture instead of being cleared at the start of it. Default: **off** — each new
    /// capture starts free.
    ///
    /// The opposite default from `rememberLastToolAndStyle` above, and deliberately so. A
    /// remembered tool is a preference about how you annotate, and it is visible the moment the
    /// editor opens. A remembered *ratio* silently constrains a rectangle you are drawing for an
    /// unrelated reason, and there is nothing on screen before the drag to say it is engaged — a
    /// 4:3 chosen once for a run of slides read as the app being hard-coded to 4:3 on the next,
    /// ordinary screenshot. So the surprising direction is the one behind the toggle.
    static var rememberAspectRatio: Bool {
        get {
            // `bool(forKey:)` already returns false when the key is absent, which is the default
            // here — no "missing means the other thing" branch to write, unlike the property above.
            UserDefaults.standard.bool(forKey: rememberAspectRatioKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: rememberAspectRatioKey)
        }
    }

    /// The tool last selected from the editor toolbar (issue #203). First-run fallback, and the
    /// fallback for a stored value this build no longer recognises (a case renamed/removed since),
    /// are both `.rectangle` — the historical fixed default, so a corrupt or stale entry degrades to
    /// "as if nothing had ever been remembered" rather than trapping on `Tool(rawValue:)`.
    ///
    /// Reading and writing this property does not itself consult `rememberLastToolAndStyle` — the
    /// call sites in `CanvasView`/`EditorToolbar` decide whether to read it (restoring on window
    /// open) or write it (recording on a toolbar tap), so the stored value simply sits unread and
    /// un-updated while the toggle is off, rather than being cleared.
    static var lastUsedTool: Tool {
        get {
            guard let raw = UserDefaults.standard.object(forKey: lastUsedToolKey) as? Int,
                  let tool = Tool(rawValue: raw) else {
                return .rectangle
            }
            return tool
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: lastUsedToolKey)
        }
    }

    /// Index into `Theme.Annotation.all` last picked from the toolbar's colour well (issue #203).
    /// First-run fallback and the fallback for an out-of-range stored value (the palette shrank, or
    /// the plist was hand-edited) are both `0` — red, the historical fixed default.
    static var lastUsedColorIndex: Int {
        get {
            let raw = UserDefaults.standard.integer(forKey: lastUsedColorIndexKey)
            return Theme.Annotation.all.indices.contains(raw) ? raw : 0
        }
        set {
            UserDefaults.standard.set(newValue, forKey: lastUsedColorIndexKey)
        }
    }

    /// Index into `Theme.Stroke.all` last picked from the toolbar's stroke-width control (issue
    /// #203). **The shape tools' stroke width only, as of issues #280 and #277** — it used to also
    /// stand in for the text tool's type size (the same three buttons meant one or the other
    /// depending on which tool was selected), but a continuous caption size cannot be expressed as a
    /// step on this ladder, so the text tool now has its own stored value (`lastUsedTextSize` below)
    /// instead of sharing this one (#280). The step tool's badge size was the other half of the same
    /// coupling and got the same treatment later (`lastUsedStepSizeIndex` below, #277) — it keeps
    /// this control's three-button *face*, just not its memory. First-run fallback and the fallback
    /// for an out-of-range stored value are both `1` — medium, the historical fixed default
    /// (`Theme.Stroke.medium`).
    ///
    /// Absent is read with `object(forKey:) as? Int`, not `integer(forKey:)`: the latter answers `0`
    /// for a missing key, which would default a fresh install to "thin" instead of "medium".
    static var lastUsedSizeIndex: Int {
        get {
            guard let raw = UserDefaults.standard.object(forKey: lastUsedSizeIndexKey) as? Int,
                  Theme.Stroke.all.indices.contains(raw) else {
                return 1
            }
            return raw
        }
        set {
            UserDefaults.standard.set(newValue, forKey: lastUsedSizeIndexKey)
        }
    }

    /// Continuous caption size (image pixels) last picked for the text tool (issue #280) — the
    /// text tool's own half of "last used size", now that it no longer shares `lastUsedSizeIndex`
    /// with the stroke-width ladder (see that property's comment for why). First-run fallback and
    /// the fallback for a value of the wrong on-disk type are both `Theme.TextSize.medium`, the
    /// historical fixed default.
    ///
    /// Stored as a `Double` (`UserDefaults` has no native `CGFloat`) and read with
    /// `object(forKey:) as? Double`, not a bare numeric accessor — the same reasoning as
    /// `lastUsedSizeIndex`'s own `object(forKey:) as? Int`: a present-but-zero stored value must
    /// read back as zero-then-clamped, not be confused with "never set" and silently redirected to
    /// the default. Clamped through `AnnotationStyle.clampedTextSize` on **both** read and write —
    /// on write so a value the toolbar already clamped is stored clamped, and on read so a value a
    /// past build wrote under a wider range, or one hand-edited via `defaults write`, can never
    /// resolve to a size the canvas can't lay out.
    static var lastUsedTextSize: CGFloat {
        get {
            guard let raw = UserDefaults.standard.object(forKey: lastUsedTextSizeKey) as? Double else {
                return Theme.TextSize.medium
            }
            return AnnotationStyle.clampedTextSize(CGFloat(raw))
        }
        set {
            UserDefaults.standard.set(Double(AnnotationStyle.clampedTextSize(newValue)), forKey: lastUsedTextSizeKey)
        }
    }

    /// Index into `Theme.Stroke.all` last picked from the size control while the step tool was
    /// selected (issue #277, the half of it #280 left standing) — the step badge's own remembered
    /// size, independent of `lastUsedSizeIndex` above. Before this existed, `StepAnnotation` read its
    /// radius straight off the shape tools' stroke width, so a thick rectangle stroke picked earlier
    /// in the session silently resized the next badge with nothing on screen explaining why.
    ///
    /// Still a ladder index rather than a continuous value like `lastUsedTextSize`: unlike the text
    /// tool, the step tool keeps the three-button stroke-width *face* of the size control (see
    /// `EditorToolbar.makeSizeItem`) — only the toolbar's memory of which button is selected is
    /// decoupled per tool, not the control itself. First-run fallback and the fallback for an
    /// out-of-range stored value are both `1` — medium — the same historical default
    /// `lastUsedSizeIndex` falls back to, and read the same defensive way: `object(forKey:) as? Int`,
    /// not `integer(forKey:)`, so a missing key reads as "never set" rather than as index 0 ("thin").
    static var lastUsedStepSizeIndex: Int {
        get {
            guard let raw = UserDefaults.standard.object(forKey: lastUsedStepSizeIndexKey) as? Int,
                  Theme.Stroke.all.indices.contains(raw) else {
                return 1
            }
            return raw
        }
        set {
            UserDefaults.standard.set(newValue, forKey: lastUsedStepSizeIndexKey)
        }
    }

    /// `ShotSumo_yyyy-MM-dd_HH-mm-ss.<ext>` — shell/URL-safe, no spaces. The extension follows
    /// `format`, which defaults to the current `saveFormat`; everything before it is the naming
    /// policy `Exporter.reserveURL` relies on.
    static func makeFilename(date: Date = Date(), format: ImageFormat = SettingsStore.saveFormat) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "ShotSumo_\(formatter.string(from: date)).\(format.fileExtension)"
    }
}
