import AppKit

/// The editor's annotation toolbar: shape tools → colour well → size → undo/redo → copy/save.
///
/// It lives in the window's **title-bar row** (`NSToolbar`, `.unifiedCompact`), Shottr-style — the
/// tools sit next to the traffic lights instead of in a floating pill over a reserved bottom strip.
/// That is what lets the window's entire content area be the capture, so a small screenshot opens in
/// a window that hugs it with no empty bands.
///
/// **Why `NSToolbar` and not an `NSTitlebarAccessoryViewController`:** the toolbar gives the native
/// row height, the drag-to-move region and traffic-light alignment for free, and — the deciding
/// factor — an automatic overflow menu once the window is narrower than the controls. A titlebar
/// accessory would need all of that hand-rolled, including a bespoke "too narrow" fallback. The
/// price is that each group must supply a `menuFormRepresentation`, so it stays fully operable from
/// the overflow menu; that is what `makeMenuForm` below is for.
///
/// One group == one view-based `NSToolbarItem`, so the controls themselves are the same hand-built
/// ones the floating pill used and nothing about them changes: `ToolbarIconButton` (never accepts
/// first responder, so clicking a tool cannot steal ⌘-shortcut routing from the canvas), template
/// icons from `ToolbarIcons` / `Tool.toolbarImage()`, and selection chrome re-resolved against the
/// live appearance in `refreshChrome()`.
@MainActor
final class EditorToolbar: NSObject, NSToolbarDelegate, NSTextFieldDelegate {

    /// Horizontal inset for the tool-picker stack so the first and last buttons sit in the straight
    /// section of the title-bar glass capsule, not under its semicircular ends (issue #370).
    /// macOS 26 capsule ends are half-circles with radius ≈ capsule height / 2; toolbar item views are
    /// `Theme.Size.toolbarButton` (28pt) tall, matching the capsule, so end radius ≈ 14pt.
    static let toolGlassCapsuleEndPadding = Theme.Size.toolbarButton / 2

    struct Callbacks {
        var onTool: ((Tool) -> Void)?
        var onColor: ((NSColor) -> Void)?
        /// The stroke-width ladder reports the chosen **index** into `Theme.Stroke.all` — fired for
        /// the shape tools only: never for `.text` (see `onTextSize` below) or `.step` (see
        /// `onStepSize` below) as of issue #277, and never for `.blur`, whose control is disabled
        /// (see `refreshChrome`) rather than routed anywhere. Resolving the index against
        /// `Theme.Stroke.all` is the controller's job, since it is the one holding the style being
        /// written.
        var onSize: ((Int) -> Void)?
        /// The text tool's continuous caption size, in image pixels, already clamped to
        /// `AnnotationStyle.textSizeRange` — reported as a **value**, not an index, because it no
        /// longer steps through a fixed ladder (issue #280). Fired by the field, the stepper, and a
        /// preset picked from this item's overflow menu while the text tool is selected.
        var onTextSize: ((CGFloat) -> Void)?
        /// The step tool's own size-ladder index into `Theme.Stroke.all` (issue #277, the half of it
        /// #280 left standing) — the step tool keeps the three-button stroke-width *face* `onSize`
        /// above reports from, but its selection is its own remembered choice, not the shape tools',
        /// so it is reported through this separate channel instead. Fired only while `.step` is
        /// selected — see `handleSizeSelection`.
        var onStepSize: ((Int) -> Void)?
        var onUndo: (() -> Void)?
        var onRedo: (() -> Void)?
        var onCopy: (() -> Void)?
        var onSave: (() -> Void)?
    }

    var callbacks = Callbacks()

    // MARK: - Items

    private enum ItemID {
        static let tools = NSToolbarItem.Identifier("app.shotsumo.editor.tools")
        static let colors = NSToolbarItem.Identifier("app.shotsumo.editor.colors")
        /// Identifier kept as `…editor.stroke` although the group is the size picker now: it is
        /// persisted in nothing (customization and autosave are both off), but it is what any
        /// existing accessibility query looks for.
        static let size = NSToolbarItem.Identifier("app.shotsumo.editor.stroke")
        static let history = NSToolbarItem.Identifier("app.shotsumo.editor.history")
        static let export = NSToolbarItem.Identifier("app.shotsumo.editor.export")

        /// Left-to-right order in the title-bar row.
        static let ordered: [NSToolbarItem.Identifier] = [tools, colors, size, history, export]
    }

    private static let colorNames = ["Red", "Blue", "Amber", "Green", "Ink"]
    private static let strokeNames = ["Thin", "Medium", "Thick"]
    private static let textSizeNames = ["Small", "Medium", "Large"]

    // MARK: - Selection state

    /// Initial selection starts from the last used tool/colour/size (issue #203), or the historical
    /// fixed defaults (rectangle / red / medium) when nothing is remembered yet or the user turned
    /// that off — `SettingsStore`'s getters already resolve first-run and out-of-range values to
    /// those same defaults, so each property below is a plain guarded read. A property initializer
    /// runs once per `EditorToolbar`, i.e. once per opened window, matching `CanvasView`'s own
    /// restore timing.
    ///
    /// As of issue #344 (step 5), the remembered tool gets one more guard: `resolveRememberedTool`
    /// falls back to `.rectangle` when the stored tool is a locked Pro one — `SettingsStore.lastUsedTool`
    /// can still hold `.blur` from a build where it was free, or from a lapsed subscription. Silent
    /// on purpose: the paywall must never appear unprompted at launch, only from a click on a
    /// locked tool.
    private var selectedTool: Tool = SettingsStore.rememberLastToolAndStyle
        ? EditorToolbar.resolveRememberedTool(SettingsStore.lastUsedTool)
        : .rectangle
    private var selectedColorIndex: Int = SettingsStore.rememberLastToolAndStyle ? SettingsStore.lastUsedColorIndex : 0
    /// Index into `Theme.Stroke.all` — the shape tools' stroke width. **No longer** the text
    /// tool's or the step tool's ladder position too; issue #280 gave the text tool its own
    /// continuous value (`selectedTextSize` below) and issue #277 gave the step tool its own ladder
    /// index (`selectedStepSizeIndex` below) — both are the fix for the same defect #277 named:
    /// the ladders sharing one index meant switching tools silently changed another tool's
    /// remembered choice too.
    private var selectedSizeIndex: Int = SettingsStore.rememberLastToolAndStyle ? SettingsStore.lastUsedSizeIndex : 1 // medium
    /// The text tool's own caption size, image pixels, already clamped to
    /// `AnnotationStyle.textSizeRange` (issue #280). Independent of `selectedSizeIndex` on purpose
    /// (see that property's comment) — this is what makes "switch tools, come back to text" leave a
    /// typed or stepped size exactly where it was, rather than reverting to whatever the stroke
    /// ladder happens to be sitting on.
    private var selectedTextSize: CGFloat = SettingsStore.rememberLastToolAndStyle
        ? SettingsStore.lastUsedTextSize
        : Theme.TextSize.medium
    /// The step tool's own index into `Theme.Stroke.all` (issue #277, the half of it #280 left
    /// standing). Independent of `selectedSizeIndex` for the same reason `selectedTextSize` is: a
    /// thick stroke picked for a rectangle must not silently resize the next step badge. Unlike
    /// the text tool, the step tool keeps the three-button stroke-width *face* of the size control
    /// (see `makeSizeItem`) — only which index that control remembers is per-tool now, not the
    /// control's shape.
    private var selectedStepSizeIndex: Int = SettingsStore.rememberLastToolAndStyle ? SettingsStore.lastUsedStepSizeIndex : 1 // medium

    // MARK: - Pro tools (issue #344)

    /// Whether `tool` is currently locked — a Pro tool `EditorAccess` does not (yet, or any more)
    /// grant. Free tools (`Tool.proFeature == nil`) are never locked. `nonisolated` because it
    /// touches no toolbar state, only `EditorAccess`'s own nonisolated mirror — which is what lets
    /// the property initializer above call it before `self` exists.
    nonisolated static func isLocked(_ tool: Tool) -> Bool {
        guard let feature = tool.proFeature else { return false }
        return !EditorAccess.isAvailable(feature)
    }

    /// Falls a stored `SettingsStore.lastUsedTool` back to `.rectangle` when it names a tool that
    /// is currently locked (issue #344, step 5) — pulled out of the `selectedTool` initializer
    /// above so the rule is unit-testable on its own, with no `EditorToolbar` instance and no
    /// AppKit chrome involved. `internal`, not `private`, for exactly that: `@testable import`
    /// reaches it directly.
    ///
    /// `isLocked` is injectable, defaulted to the real, live `EditorToolbar.isLocked` above — the
    /// same split `AccessGate.access(hasSubscription:earlyInstall:)` and `Exporter.effectiveFormat`
    /// use, and for the same reason: the hosted test suite's `AccessGate.isBypassedForTesting`
    /// makes the live answer always "unlocked", so the fallback itself is only assertable through
    /// a fake predicate.
    nonisolated static func resolveRememberedTool(_ stored: Tool, isLocked: (Tool) -> Bool = EditorToolbar.isLocked) -> Tool {
        isLocked(stored) ? .rectangle : stored
    }

    // MARK: - Controls kept for selection / appearance chrome

    private var toolButtons: [NSButton] = []
    /// One lock badge per Pro tool button, keyed by the tool it overlays — see `makeToolButton`
    /// and `refreshChrome`. Free tools have no entry.
    private var lockBadges: [Tool: NSImageView] = [:]
    private var colorButtons: [NSButton] = []
    /// One stroke-width button — see `makeSizeItem`. Named references rather than walking
    /// `subviews`: the group used to tint "whatever is inside the button", which was fine while the
    /// bar was the only child and silently wrong the moment a second arrived.
    ///
    /// Until issue #280 this button also carried a second, text-tool face (an "A" glyph swapped in
    /// via `isHidden`) — replaced by `TextSizeControl` below, a wholly separate control rather than
    /// a second face on this one, because a continuous value has no ladder position to paint a bar
    /// or a lettered button at.
    private struct SizeControl {
        let button: NSButton
        /// Stroke-width bar. Hidden in its entirety (the whole button, not just this bar) while the
        /// text tool is selected — see `refreshChrome`.
        let bar: NSView
    }

    private var sizeControls: [SizeControl] = []
    /// The text tool's size control — a compact numeric field plus a stepper, replacing the stroke
    /// buttons in the same toolbar slot while `.text` is selected (issue #280). See `makeSizeItem`'s
    /// doc comment for why this is a second control rather than a second face on `SizeControl`.
    /// Optional and filled in by `makeSizeItem()`: `refreshChrome()` runs once per constructed group
    /// (`makeItem`'s own doc comment), including before the size group exists at all, so every use
    /// below is an `if let` rather than an assumed-built force-unwrap.
    private struct TextSizeControl {
        /// Field + stepper together, so `refreshChrome` toggles visibility in one place rather than
        /// keeping the two views' `isHidden` in sync by hand.
        let row: NSStackView
        let field: NSTextField
        let stepper: NSStepper
    }

    private var textSizeControl: TextSizeControl?
    private var dividerLines: [NSView] = []
    /// Overflow-menu mirrors of the three pickers — their checkmarks track the same selection.
    private var toolMenuItems: [NSMenuItem] = []
    private var colorMenuItems: [NSMenuItem] = []
    private var sizeMenuItems: [NSMenuItem] = []
    /// Appearance anchor for `performAsCurrentDrawingAppearance`: any installed item view resolves
    /// the window's effective appearance (they all share it).
    private weak var appearanceAnchor: NSView?

    /// Built once per identifier. AppKit may ask for an item again while it rebuilds the row, and
    /// handing back a fresh view each time would leave `toolButtons` & co. pointing at orphaned
    /// buttons — selection chrome would then repaint invisible views instead of the live ones.
    private var items: [NSToolbarItem.Identifier: NSToolbarItem] = [:]

    private let toolbar = NSToolbar(identifier: "app.shotsumo.editor")

    override init() {
        super.init()
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.delegate = self
    }

    /// Installs the toolbar into `window`'s title-bar row: `.unifiedCompact` merges it into the
    /// traffic-light row at the compact height, and the title is hidden so the controls start right
    /// after the window buttons. The window keeps its `title` for the Window menu / accessibility.
    ///
    /// `forceBuildItems()` runs first so `areEssentialGroupsVisible` below can answer meaningfully
    /// the moment this method returns — see that method's own comment for why item construction
    /// cannot be left to AppKit's own timing here.
    func install(in window: NSWindow) {
        forceBuildItems()
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.toolbar = toolbar
        refreshChrome()
    }

    /// Builds every default toolbar item synchronously, rather than waiting for AppKit to ask for
    /// them.
    ///
    /// Normally `toolbar(_:itemForItemIdentifier:willBeInsertedIntoToolbar:)` is called lazily by
    /// AppKit while it lays out the title-bar row — a process with no public completion hook. The
    /// opening-width floor (`essentialGroupsMinimumWidth` below) needs `toolbar.visibleItems` to
    /// answer correctly the moment `install(in:)` returns, so this calls the delegate method on
    /// itself for every default identifier the same way AppKit would. Idempotent:
    /// `itemForItemIdentifier` already returns the cached item on a repeat call (see its own
    /// guard), so this can never build a group twice.
    private func forceBuildItems() {
        for id in ItemID.ordered {
            _ = toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: true)
        }
    }

    // MARK: - Opening-width floor (issue #173)

    /// The two "essential" groups the opening-width floor exists to protect — the tool picker and
    /// the export actions, i.e. exactly the two groups built with `priority: .high` above (see
    /// `makeToolsItem` / `makeExportItem`): the shape tools are the entire reason the editor
    /// exists, and the copy/save actions are "the two actions the whole editor exists for". The
    /// colour, size and history groups are `.low` / `.standard` and are expected to overflow into
    /// the title bar's `»` menu first on a narrow window — that is correct AppKit behaviour, not a
    /// bug this floor needs to prevent.
    ///
    /// Exposed (not `private`) so the min-width unit tests can look these same identifiers up in
    /// the real, laid-out `NSToolbar.visibleItems` themselves, rather than duplicating the literal
    /// identifier strings.
    static let essentialItemIdentifiers: [NSToolbarItem.Identifier] = [ItemID.tools, ItemID.export]

    /// Whether AppKit currently reports **both** essential groups in `toolbar.visibleItems` — the
    /// real, public oracle AppKit itself uses to decide what the title-bar row is showing, versus
    /// what it pushed into the `»` overflow menu.
    ///
    /// This class does not try to reconstruct that decision from `fittingSize` sums. An earlier
    /// version of this fix summed the essential items' `fittingSize` plus a hand-estimated margin
    /// for the traffic lights and the overflow control, and it was wrong: AppKit wraps every
    /// toolbar item in its own container with undocumented internal padding, and reserves further,
    /// also-undocumented space for the `»` control once anything collapses — neither figure is
    /// exposed by any public API, or safe to assume stable across macOS versions. `visibleItems`
    /// IS public, so `essentialGroupsMinimumWidth` below bisects a disposable window's own width
    /// and reads the answer back from here directly, which is both more honest and more
    /// future-proof than re-deriving that private layout math by hand.
    var areEssentialGroupsVisible: Bool {
        let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
        return Self.essentialItemIdentifiers.allSatisfy { visible.contains($0) }
    }

    /// Minimum title-bar row width, in points, at which a FRESH window opening directly there
    /// keeps both essential groups out of the `»` overflow menu. Measured once, lazily, the first
    /// time any editor window needs it, and cached for the rest of the process's life (`static
    /// let`): the answer depends only on this toolbar's own fixed content (seven tool buttons, two
    /// export buttons, their labels and theme constants) and the traffic-light chrome — all sized
    /// in points, independent of which screen/backing scale a capture came from, and independent
    /// of the captured image itself.
    static let essentialGroupsMinimumWidth: CGFloat = measureEssentialGroupsMinimumWidth()

    /// Bisects toward the minimum width above, using a **fresh `NSWindow` + `EditorToolbar` pair
    /// for every single trial**, never reusing one across trials.
    ///
    /// That is not caution for its own sake — it was measured to matter (issue #173's PR
    /// discussion). Building this fix, three increasingly careful attempts were tried on ONE
    /// long-lived window, reused across every trial: a plain bisection (jumping the frame width up
    /// and down, as binary search does), a version that reset the frame back to a tiny baseline
    /// before every jump (to rule out narrowing-only hysteresis), and a version that only ever
    /// moved the width down, never back up. All three converged to a DIFFERENT answer, and a
    /// `visibleItems` recheck of each answer — on the exact same reused window, moments after it
    /// was "confirmed" — sometimes came back false: the more times a single window's toolbar had
    /// already been laid out, the more generously (and unreliably) it kept reporting items
    /// visible, independent of which direction the widths moved in. Only a brand-new,
    /// laid-out-exactly-once window reproduced a stable, reproducible answer across repeated
    /// independent checks — which is also the only configuration that actually matches how a real
    /// capture opens (every editor window is laid out exactly once, at whatever its final width
    /// turns out to be). So this builds a throwaway window and toolbar per width, asks it once via
    /// `areEssentialGroupsVisible`, and discards it — mirroring a real editor window's own one-shot
    /// layout, and sidestepping the reused-window drift entirely.
    ///
    /// The throwaway windows are never ordered on screen, and this whole search runs at most once
    /// per process (cached by `essentialGroupsMinimumWidth`'s `static let`), so the extra window
    /// churn during this one calibration pass is not a cost any actual capture pays.
    private static func measureEssentialGroupsMinimumWidth() -> CGFloat {
        // A generic small content size: this calibrates the TOOLBAR alone, so the exact figure
        // doesn't matter, only that it starts comfortably below any plausible floor.
        let startingSize = NSSize(width: 20, height: 15)
        let screenWidth = NSScreen.main?.visibleFrame.width ?? 1440

        func essentialsVisible(at width: CGFloat) -> Bool {
            let toolbar = EditorToolbar()
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: startingSize),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            // Without this, `close()` below double-releases under ARC (the classic Swift+AppKit
            // `isReleasedWhenClosed` gotcha — the same reason the real editor window sets it, see
            // `EditorWindowController.init`) — it doesn't crash *this* call, but corrupts the heap
            // enough that XCTest's post-test memory audit reliably segfaults a few calls later.
            window.isReleasedWhenClosed = false
            toolbar.install(in: window)
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: false)
            let result = toolbar.areEssentialGroupsVisible
            window.close()
            return result
        }

        let lo0 = startingSize.width
        let hi0 = max(screenWidth, lo0)

        // Degenerate bounds first: even the widest allowed width (the screen) can't fit both
        // groups (a pathologically narrow display), or the toolbar's own tiny starting size
        // already suffices (should never happen for seven tool buttons plus export, but cheap to
        // guard) — either way there is nothing to bisect.
        guard essentialsVisible(at: hi0) else { return hi0 }
        if essentialsVisible(at: lo0) { return lo0 }

        var lo = lo0
        var hi = hi0
        // 20 halvings of a range on the order of a screen width lands well under a point of
        // precision — AppKit's own layout resolves to whole/half points anyway — and each
        // iteration pays for one throwaway window, so this stays a small, fixed, one-time cost.
        for _ in 0..<20 {
            let mid = (lo + hi) / 2
            if essentialsVisible(at: mid) {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hi
    }

    /// Updates the toolbar's own selection state and repaints its chrome (selection ring, overflow
    /// menu checkmarks) to match `tool`, without invoking `callbacks.onTool` — used by the XCUITest
    /// command bridge, which applies the tool to the canvas directly and only needs the toolbar to
    /// visually follow along.
    func setSelectedTool(_ tool: Tool) {
        selectedTool = tool
        refreshChrome()
    }

    /// Repaints lock badges and the other per-tool chrome against the current `EditorAccess`
    /// answer, **and** revalidates the current selection against it (issues #349, #350).
    /// `EditorWindowController` calls this when `EditorAccess.accessDidChangeNotification` fires,
    /// so a purchase or restore made from the paywall unlocks Pixelate/Spotlight/Step here
    /// immediately, with no relaunch — and, as of #349/#350, so does the reverse: a lapse or a
    /// late `.notGrandfathered` verdict falls a now-locked selection back, and a late verdict that
    /// finally unlocks the remembered tool recovers a selection this window downgraded before the
    /// verdict arrived.
    ///
    /// Before this, only chrome was repainted here — `selectedTool` (and, transitively,
    /// `CanvasView.currentTool`, which only ever follows the toolbar) was never told about an
    /// access change at all, so a tool that became locked while selected kept drawing for the rest
    /// of the session, and a tool downgraded before the verdict arrived stayed downgraded forever.
    ///
    /// Returns the tool the selection changed to, or `nil` when the live selection was already
    /// valid — `EditorWindowController` applies a non-`nil` result to `CanvasView.currentTool`
    /// directly, since this toolbar holds no reference to the canvas and the two must never
    /// disagree about which tool is live. Deliberately **not** routed through `callbacks.onTool`:
    /// that closure also counts as user interaction for the idle-close clock
    /// (`EditorWindowController.noteInteraction()`), and an access change arriving in the
    /// background is not that.
    @discardableResult
    func refreshAccessChrome() -> Tool? {
        let revalidated = Self.revalidatedSelection(
            live: selectedTool,
            stored: SettingsStore.lastUsedTool,
            remembering: SettingsStore.rememberLastToolAndStyle
        )
        if let revalidated {
            // `selectTool` both repaints chrome and persists the change (when remembering is on),
            // which is exactly what closes the second half of #349: a locked selection's fallback
            // is written back to `lastUsedTool` immediately, so it cannot resurface on the next
            // window.
            selectTool(revalidated)
        } else {
            // No selection change, but a *different* tool's lock state may still have moved (e.g.
            // Pixelate unlocked while Rectangle stays selected) — badges always need a repaint.
            refreshChrome()
        }
        return revalidated
    }

    /// The pure decision behind `refreshAccessChrome()` (issues #349, #350): given the live
    /// selection and the remembered tool, decide whether an access change should move the
    /// selection, and to what. `nil` means "the live selection is still valid, leave it alone".
    ///
    /// Two directions, not one:
    ///  - **Lock** (#349): `live` itself just became locked — fall back exactly the way
    ///    `resolveRememberedTool` already falls back a freshly-read stored tool, reused here
    ///    rather than reinvented.
    ///  - **Unlock / recovery** (#350): recovers `stored` only when `live` is **exactly**
    ///    `.rectangle` AND `stored` is a **Pro** tool (`Tool.proFeature != nil`) that is now
    ///    unlocked. That combination is the one situation `.rectangle` can mean "a downgrade
    ///    happened here" rather than "the user picked Rectangle": `.rectangle` is both the
    ///    historical fixed default AND the fallback `resolveRememberedTool` produces for a locked
    ///    stored tool at window-open time — the *only* case worth replaying is undoing that
    ///    fallback once the verdict resolves, not pulling a live selection toward a stored value
    ///    for any other reason. A **free** `stored` tool never triggers recovery even with
    ///    `live == .rectangle`: nothing about a free tool's remembered choice was ever downgraded,
    ///    so `.rectangle` there just means the user is using it — recovering into some other
    ///    free tool the user is no longer on would yank the selection out from under them mid-edit
    ///    on an unrelated access change (a renewal notice, a restore, the verdict finally
    ///    landing). Guarded on `remembering` too: with it off, `stored` never selected `live` in
    ///    the first place.
    ///
    /// This is deliberately narrower than "recover whenever `stored` disagrees with `live`" — an
    ///  earlier version of this rule did exactly that and wrongly recovered a live **free** tool
    /// the user had simply, deliberately switched to, whenever some unrelated Pro tool happened to
    /// be `stored` (caught by `testNoChangeForAFreeToolRegardlessOfStoredMismatch`). Restricting
    /// `live` to `.rectangle` is what rules that out: a free tool other than `.rectangle` can only
    /// be live because someone chose it, never because of a downgrade.
    ///
    /// A free `static func` taking every input as a parameter, `isLocked` injected and defaulted
    /// to the real, live `EditorToolbar.isLocked` — the same seam `resolveRememberedTool` already
    /// uses, and for the same reason: the hosted test suite's `AccessGate.isBypassedForTesting`
    /// makes the live answer always "unlocked", so either direction is only assertable through a
    /// fake predicate.
    nonisolated static func revalidatedSelection(
        live: Tool,
        stored: Tool,
        remembering: Bool,
        isLocked: (Tool) -> Bool = EditorToolbar.isLocked
    ) -> Tool? {
        if isLocked(live) { return .rectangle }
        guard remembering, live == .rectangle, stored.proFeature != nil else { return nil }
        let remembered = resolveRememberedTool(stored, isLocked: isLocked)
        return remembered != .rectangle ? remembered : nil
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ItemID.ordered
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ItemID.ordered
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if let existing = items[itemIdentifier] { return existing }

        let built: NSToolbarItem?
        switch itemIdentifier {
        case ItemID.tools: built = makeToolsItem()
        case ItemID.colors: built = makeColorsItem()
        case ItemID.size: built = makeSizeItem()
        case ItemID.history: built = makeHistoryItem()
        case ItemID.export: built = makeExportItem()
        default: built = nil
        }
        if let built { items[itemIdentifier] = built }
        return built
    }

    // MARK: - Groups

    private func makeToolsItem() -> NSToolbarItem {
        var controls: [NSView] = []
        for tool in Tool.allCases {
            let button = makeToolButton(tool)
            toolButtons.append(button)
            controls.append(button)
        }
        toolMenuItems = Tool.allCases.map { tool in
            let item = NSMenuItem(title: tool.title, action: #selector(toolTapped(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tool.rawValue
            item.image = tool.toolbarImage()
            return item
        }
        return makeItem(
            id: ItemID.tools,
            label: "Tool",
            leadingDivider: false,
            // Most important group: last to be pushed into the overflow menu.
            priority: .high,
            controls: controls,
            menuChildren: toolMenuItems,
            capsuleEndHorizontalPadding: Self.toolGlassCapsuleEndPadding
        )
    }

    private func makeColorsItem() -> NSToolbarItem {
        var controls: [NSView] = []
        for (index, color) in Theme.Annotation.all.enumerated() {
            let name = Self.colorNames.indices.contains(index) ? Self.colorNames[index] : "Colour"
            let button = makeColorButton(color: color, index: index, name: name)
            colorButtons.append(button)
            controls.append(button)
        }
        colorMenuItems = Theme.Annotation.all.indices.map { index in
            let name = Self.colorNames.indices.contains(index) ? Self.colorNames[index] : "Colour"
            let item = NSMenuItem(title: name, action: #selector(colorTapped(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            return item
        }
        return makeItem(
            id: ItemID.colors,
            label: "Colour",
            leadingDivider: true,
            // Cheapest to reach from a menu (a colour is just a name), so it overflows first.
            priority: .low,
            controls: controls,
            menuChildren: colorMenuItems
        )
    }

    /// The size picker — one toolbar item wearing two entirely different controls depending on the
    /// live tool (issue #197, reshaped by #280 and #277).
    ///
    /// For every tool but `.text` it is three buttons, a **stroke width** ladder
    /// (`Theme.Stroke.all`) unchanged since #197: `.blur` ignores the width entirely — it has
    /// nothing to apply it to (see `AnnotationStyle`) — and as of #277 its buttons are **disabled**
    /// rather than merely inert, so a click visibly does nothing instead of highlighting and
    /// changing nothing (see `refreshChrome`). `.spotlight` used to ignore the width the same way
    /// but, as of #279, the width (and the colour picker's choice) now sets its optional outline, so
    /// its face stays live. `.step` also stays live — its badge scales with this same ladder (issue
    /// #264) — but as of #277 the index it reads and writes is its own (`selectedStepSizeIndex`),
    /// not the shape tools' (`selectedSizeIndex`): before that, a thick stroke picked for a
    /// rectangle silently resized the next badge, with nothing on screen explaining why.
    ///
    /// For `.text` it is a compact numeric field plus a stepper (`TextSizeControl`), letting a
    /// caption take **any** size in `AnnotationStyle.textSizeRange` rather than one of three fixed
    /// steps (issue #280 — the three-button ladder used to double as the text size too, swapped in
    /// by an `isHidden` flip on the very same buttons; a continuous value has no ladder position for
    /// that flip to land on, so this is a second control in the same slot instead of a second face
    /// on the first one). The three presets survive as this item's `menuFormRepresentation` — the
    /// same `sizeMenuItems` the stroke ladder already builds, retitled and re-checked against an
    /// *exact* value match rather than an index (see `refreshChrome`) — so "Small/Medium/Large" stay
    /// one click away through the overflow path this item already has, without the row ever
    /// permanently reserving space for both faces at once.
    ///
    /// One toolbar item rather than a sixth group, still: the row already collapses into an
    /// overflow menu on a small capture (issue #173), and reserving permanent space for a control
    /// that only ever applies to one tool would starve the rest. Measured consequence of the two
    /// faces now being genuinely different widths (not just different glyphs on the same three
    /// buttons): the text face is *narrower* than the three-button face, so the row **shrinks**
    /// when switching to `.text` rather than growing — nothing is ever pushed into overflow by a
    /// tool switch, which a wider replacement would risk.
    ///
    /// What is kept across a tool switch is each destination's *own* value — `selectedSizeIndex` for
    /// the shape tools' stroke ladder, `selectedTextSize` for the caption size, `selectedStepSizeIndex`
    /// for the step badge — no longer one shared index (that coupling was issue #277's whole
    /// complaint; #280 removed the text half, this removes the step half).
    private func makeSizeItem() -> NSToolbarItem {
        var controls: [NSView] = []
        for index in Theme.Stroke.all.indices {
            let control = makeSizeControl(index: index)
            sizeControls.append(control)
            controls.append(control.button)
        }
        let textControl = makeTextSizeControl()
        textSizeControl = textControl
        controls.append(textControl.row)

        sizeMenuItems = Theme.Stroke.all.indices.map { index in
            let item = NSMenuItem(title: Self.sizeName(index), action: #selector(sizeTapped(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            return item
        }
        return makeItem(
            id: ItemID.size,
            label: "Size",
            leadingDivider: true,
            priority: .low,
            controls: controls,
            menuChildren: sizeMenuItems
        )
    }

    /// Name of the choice at `index` in whichever ladder is live — the two read differently enough
    /// ("Thin" vs "Small") that reusing one set of words for both would misdescribe one of them.
    private static func sizeName(_ index: Int, forText: Bool = false) -> String {
        let names = forText ? textSizeNames : strokeNames
        return names.indices.contains(index) ? names[index] : "Size"
    }

    private func makeHistoryItem() -> NSToolbarItem {
        let undo = makeActionButton(
            image: ToolbarIcons.system("arrow.uturn.backward", accessibilityDescription: "Undo"),
            tooltip: "Undo (⌘Z)",
            action: #selector(undoTapped),
            accessibilityID: "editor.undo"
        )
        let redo = makeActionButton(
            image: ToolbarIcons.system("arrow.uturn.forward", accessibilityDescription: "Redo"),
            tooltip: "Redo (⌘⇧Z)",
            action: #selector(redoTapped),
            accessibilityID: "editor.redo"
        )
        return makeItem(
            id: ItemID.history,
            label: "History",
            leadingDivider: true,
            priority: .standard,
            controls: [undo, redo],
            menuChildren: [
                makeMenuItem(title: "Undo", action: #selector(undoTapped)),
                makeMenuItem(title: "Redo", action: #selector(redoTapped)),
            ]
        )
    }

    private func makeExportItem() -> NSToolbarItem {
        // Save uses a floppy glyph (SF Symbols has none; a download arrow read wrong).
        let copy = makeActionButton(
            image: ToolbarIcons.system("doc.on.doc", accessibilityDescription: "Copy"),
            tooltip: "Copy (⌘C)",
            action: #selector(copyTapped),
            accessibilityID: "editor.copy"
        )
        let save = makeActionButton(
            image: ToolbarIcons.floppyDisk(accessibilityDescription: "Save"),
            tooltip: "Save (⌘S)",
            action: #selector(saveTapped),
            accessibilityID: "editor.save"
        )
        return makeItem(
            id: ItemID.export,
            label: "Export",
            leadingDivider: true,
            // The two actions the whole editor exists for: keep them on screen.
            priority: .high,
            controls: [copy, save],
            menuChildren: [
                makeMenuItem(title: "Copy", action: #selector(copyTapped)),
                makeMenuItem(title: "Save", action: #selector(saveTapped)),
            ]
        )
    }

    /// Wraps one group's controls in a view-based toolbar item.
    private func makeItem(
        id: NSToolbarItem.Identifier,
        label: String,
        leadingDivider: Bool,
        priority: NSToolbarItem.VisibilityPriority,
        controls: [NSView],
        menuChildren: [NSMenuItem],
        capsuleEndHorizontalPadding: CGFloat = 0
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.view = makeGroupView(
            leadingDivider: leadingDivider,
            controls: controls,
            capsuleEndHorizontalPadding: capsuleEndHorizontalPadding
        )
        // A view-based item has no action of its own; AppKit's target/action validation would
        // therefore disable it. The controls inside are always live, so opt out.
        item.autovalidates = false
        item.visibilityPriority = priority
        item.menuFormRepresentation = makeMenuForm(title: label, children: menuChildren)
        // Paint the initial selection (rectangle / red / medium) as soon as a group exists. AppKit
        // decides *when* it asks for items, so this cannot wait for `install` to be the last word —
        // `refreshChrome` is idempotent, so running it per group is free.
        refreshChrome()
        return item
    }

    /// Horizontal row of controls, optionally preceded by a hairline that separates it from the
    /// group before it. The divider is *leading* on purpose: groups drop into the overflow menu from
    /// the trailing end, so a leading hairline can never end up dangling after the last visible one.
    private func makeGroupView(
        leadingDivider: Bool,
        controls: [NSView],
        capsuleEndHorizontalPadding: CGFloat = 0
    ) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Theme.Space.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        if leadingDivider { stack.addArrangedSubview(makeDivider()) }
        for control in controls { stack.addArrangedSubview(control) }

        let group = ToolbarGroupView()
        group.onAppearanceChange = { [weak self] in self?.refreshChrome() }
        group.translatesAutoresizingMaskIntoConstraints = false
        group.addSubview(stack)
        let pad = capsuleEndHorizontalPadding
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: group.topAnchor),
            stack.bottomAnchor.constraint(equalTo: group.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: group.leadingAnchor, constant: pad),
            stack.trailingAnchor.constraint(equalTo: group.trailingAnchor, constant: -pad),
        ])
        if appearanceAnchor == nil { appearanceAnchor = group }
        return group
    }

    /// Submenu shown for a group once it is pushed into the toolbar's overflow menu.
    private func makeMenuForm(title: String, children: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        for child in children { submenu.addItem(child) }
        parent.submenu = submenu
        return parent
    }

    private func makeMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - Controls

    private func makeToolButton(_ tool: Tool) -> NSButton {
        let button = ToolbarIconButton(image: tool.toolbarImage(), target: self, action: #selector(toolTapped(_:)))
        button.tag = tool.rawValue
        button.bezelStyle = .shadowlessSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = tool.toolTip
        button.setAccessibilityLabel(tool.toolTip)
        // Stable XCUITest handle — additive; labels/tooltips above are unchanged for humans.
        button.setAccessibilityIdentifier(Self.accessibilityID(for: tool))
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
            button.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
        ])
        if tool.proFeature != nil {
            let badge = Self.makeLockBadge(for: tool)
            button.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: 11),
                badge.heightAnchor.constraint(equalToConstant: 11),
                badge.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -1),
                badge.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -1),
            ])
            lockBadges[tool] = badge
        }
        return button
    }

    /// A small "locked" badge overlaid on a Pro tool's button (issue #344). Never the only signal
    /// that a tool is unavailable — `refreshChrome` also disables neither the button nor its tap
    /// target, since a locked tool must stay clickable to reach `EditorAccess.promptToUnlock` — but
    /// the one visible enough to read as "this costs something" rather than "this is broken".
    /// Hidden by default; `refreshChrome` is what decides whether it shows.
    private static func makeLockBadge(for tool: Tool) -> NSImageView {
        let glyph = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 6, weight: .bold))
        let badge = LockBadgeView(image: glyph ?? NSImage())
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.imageScaling = .scaleProportionallyUpOrDown
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        badge.layer?.cornerRadius = 5.5
        badge.contentTintColor = .white
        badge.isHidden = true
        // Its own AX identifier (issue #344, step 4) so `ShotSumoUITests` can find a locked tool
        // without depending on the button underneath ever changing its own identifier.
        badge.setAccessibilityElement(true)
        badge.setAccessibilityLabel("Locked — ShotSumo Pro")
        badge.setAccessibilityIdentifier("\(Self.accessibilityID(for: tool)).locked")
        return badge
    }

    private func makeActionButton(
        image: NSImage,
        tooltip: String,
        action: Selector,
        accessibilityID: String
    ) -> NSButton {
        let button = ToolbarIconButton(image: image, target: self, action: action)
        button.bezelStyle = .shadowlessSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.setAccessibilityIdentifier(accessibilityID)
        button.contentTintColor = .labelColor
        button.wantsLayer = true
        button.layer?.cornerRadius = Theme.Radius.button
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
            button.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
        ])
        return button
    }

    private func makeColorButton(color: NSColor, index: Int, name: String) -> NSButton {
        let diameter = Theme.Size.menuIcon
        let button = ToolbarIconButton(title: "", target: self, action: #selector(colorTapped(_:)))
        button.tag = index
        button.bezelStyle = .shadowlessSquare
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = Theme.Annotation.cgColor(color)
        button.layer?.cornerRadius = diameter / 2
        button.toolTip = name
        button.setAccessibilityLabel(name)
        button.setAccessibilityIdentifier("editor.color.\(name.lowercased())")
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: diameter),
            button.heightAnchor.constraint(equalToConstant: diameter),
        ])
        return button
    }

    /// One stroke-width button: a bar whose height is the stroke-width token (3/6/9). Hidden in its
    /// entirety while the text tool is selected (issue #280) — see `refreshChrome`; before #280 this
    /// button carried a second "A" face instead of hiding, which `TextSizeControl` replaces.
    private func makeSizeControl(index: Int) -> SizeControl {
        let width = Theme.Stroke.all[index]
        // Bar height mirrors the stroke width token (3/6/9); width is the space-m pill track.
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.cornerRadius = Theme.Space.xs / 2
        bar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalToConstant: Theme.Space.m + Theme.Space.xs / 2),
            bar.heightAnchor.constraint(equalToConstant: max(width, Theme.Space.xs / 2)),
        ])

        let button = ToolbarIconButton(title: "", target: self, action: #selector(sizeTapped(_:)))
        button.tag = index
        button.bezelStyle = .shadowlessSquare
        button.isBordered = false
        button.wantsLayer = true
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(bar)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Theme.Size.toolbarButton - Theme.Space.xs),
            button.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
            bar.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            bar.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        button.identifier = NSUserInterfaceItemIdentifier("size-\(index)")
        return SizeControl(button: button, bar: bar)
    }

    /// The text tool's size control (issue #280): a narrow numeric field showing the live size in
    /// image pixels, plus a stepper for `AnnotationStyle.textSizeStep` increments. Deliberately
    /// **not** the three-button face this replaces — see `makeSizeItem`'s doc comment for why a
    /// continuous value gets its own control rather than a third face on `SizeControl` — and
    /// deliberately narrower than that three-button row, which is what makes the row shrink on
    /// switching to `.text` instead of growing (the property `makeSizeItem` calls out as measured).
    ///
    /// The field commits through the `NSTextFieldDelegate` conformance below
    /// (`controlTextDidEndEditing`) rather than an `action`/target pair: a plain `NSTextField`'s
    /// action only fires on Return, while the delegate callback also fires on focus loss (tab away,
    /// click elsewhere) — both are "the user is done typing a value" and both must clamp and commit.
    private func makeTextSizeControl() -> TextSizeControl {
        let field = NSTextField()
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.isEditable = true
        field.isSelectable = true
        field.alignment = .center
        field.font = .systemFont(ofSize: 11, weight: .regular)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityIdentifier("editor.size.text.field")
        NSLayoutConstraint.activate([
            field.widthAnchor.constraint(equalToConstant: 34),
            field.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton - Theme.Space.xs),
        ])

        let stepper = NSStepper()
        stepper.minValue = Double(AnnotationStyle.textSizeRange.lowerBound)
        stepper.maxValue = Double(AnnotationStyle.textSizeRange.upperBound)
        stepper.increment = Double(AnnotationStyle.textSizeStep)
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(textSizeStepperChanged(_:))
        stepper.translatesAutoresizingMaskIntoConstraints = false
        stepper.setAccessibilityIdentifier("editor.size.text.stepper")

        let row = NSStackView(views: [field, stepper])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Theme.Space.xs
        row.translatesAutoresizingMaskIntoConstraints = false
        return TextSizeControl(row: row, field: field, stepper: stepper)
    }

    /// XCUITest identifiers for tool buttons — kept in one place so tests and chrome stay aligned.
    private static func accessibilityID(for tool: Tool) -> String {
        switch tool {
        case .rectangle: return "editor.tool.rectangle"
        case .ellipse: return "editor.tool.ellipse"
        case .arrow: return "editor.tool.arrow"
        case .text: return "editor.tool.text"
        case .blur: return "editor.tool.blur"
        case .spotlight: return "editor.tool.spotlight"
        case .step: return "editor.tool.step"
        }
    }

    private func makeDivider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        dividerLines.append(line)
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton - Theme.Space.s),
        ])
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(line)
        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalToConstant: 1 + Theme.Space.s),
            wrapper.heightAnchor.constraint(equalToConstant: Theme.Size.toolbarButton),
            line.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
        ])
        return wrapper
    }

    // MARK: - Selection / appearance chrome

    /// Resolve tool selection, colour rings, stroke-width buttons and dividers against the current
    /// appearance so light mode never paints white-on-white (they use `Theme.Color.ink`), and
    /// mirror the same selection into the overflow submenus.
    ///
    /// It is also where the size group changes what it *is*: whether the stroke buttons or the
    /// text-size field/stepper are visible, and whether the overflow menu's three presets describe
    /// the stroke ladder or the caption size (issue #280), are recomputed from `selectedTool` here
    /// rather than in the tool action, so the group is dressed correctly however it was reached — a
    /// toolbar tap, the overflow menu, or `setSelectedTool` from the UITest bridge.
    private func refreshChrome() {
        let isTextTool = selectedTool == .text
        // Which index the three-button face displays/writes while it is showing (issue #277): the
        // step tool's own remembered choice while `.step` is selected, the shape tools' shared one
        // otherwise. `.blur` still reads `selectedSizeIndex` here — it just can't act on it, which
        // `sizeControlEnabled` below is what actually communicates.
        let displayedSizeIndex = selectedTool == .step ? selectedStepSizeIndex : selectedSizeIndex
        // `.blur` ignores stroke width entirely (see `AnnotationStyle`) and has nothing to apply the
        // control to; every other non-text tool (including `.spotlight`, which uses it for the
        // optional outline as of #279, and `.step`, which uses it for its own badge size as of
        // #277) is live. A disabled-but-visible control reads as "does not apply here", which issue
        // #277 asks for explicitly — the alternative, hiding it, would look identical to `.text`'s
        // wholly different control and suggest a size choice still exists somewhere.
        let sizeControlEnabled = selectedTool != .blur
        let appearance = appearanceAnchor?.effectiveAppearance ?? NSApp.effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            for button in toolButtons {
                let selected = button.tag == selectedTool.rawValue
                if let iconButton = button as? ToolbarIconButton {
                    iconButton.setSelectionHighlighted(
                        selected,
                        fillColor: selected ? Theme.Color.accent : nil
                    )
                }
                button.contentTintColor = selected ? .white : .labelColor
                // Lock badge (issue #344): re-evaluated on every repaint, not just at build time,
                // so a purchase or a lapse made while this window is already open — forwarded via
                // `EditorAccess.accessDidChangeNotification` — shows up immediately, no relaunch.
                if let tool = Tool(rawValue: button.tag) {
                    lockBadges[tool]?.isHidden = !Self.isLocked(tool)
                }
            }

            for button in colorButtons {
                let selected = button.tag == selectedColorIndex
                if selected {
                    button.layer?.borderWidth = 2
                    button.layer?.borderColor = Theme.Color.ink.withAlphaComponent(0.85).cgColor
                } else {
                    button.layer?.borderWidth = 1
                    button.layer?.borderColor = Theme.Color.ink.withAlphaComponent(0.2).cgColor
                }
            }

            // Hidden as a whole for `.text` (issue #280), not swapped for a second face — the text
            // tool's replacement is `textSizeControl` below, a different control entirely.
            for control in sizeControls {
                let index = control.button.tag
                control.button.isHidden = isTextTool
                control.button.isEnabled = sizeControlEnabled
                // Disabled reads as faded rather than merely inert (issue #277: a control that
                // cannot apply should look unavailable, not just fail to respond to a click).
                control.button.alphaValue = sizeControlEnabled ? 1.0 : 0.35
                control.bar.layer?.backgroundColor = Theme.Color.ink
                    .withAlphaComponent(index == displayedSizeIndex ? 1.0 : 0.4)
                    .cgColor

                let label = sizeControlEnabled
                    ? "Stroke: \(Self.sizeName(index))"
                    : "Stroke width does not apply to \(selectedTool.title)"
                control.button.toolTip = label
                control.button.setAccessibilityLabel(label)
                // Identifier keyed on the position, not the word: the word changes with the tool,
                // and a handle that moves under a test is not a handle.
                control.button.setAccessibilityIdentifier("editor.size.\(index)")
            }

            for line in dividerLines {
                line.layer?.backgroundColor = Theme.Color.ink.withAlphaComponent(0.18).cgColor
            }
        }

        // Kept in sync with `selectedTextSize` even while hidden, so it never flashes a stale
        // number the instant `.text` is picked again.
        if let textSizeControl {
            textSizeControl.row.isHidden = !isTextTool
            let rounded = Int(selectedTextSize.rounded())
            textSizeControl.field.stringValue = "\(rounded)"
            textSizeControl.stepper.doubleValue = Double(selectedTextSize)
            let label = "Text size: \(rounded) px"
            textSizeControl.field.toolTip = label
            textSizeControl.field.setAccessibilityLabel(label)
        }

        for item in toolMenuItems {
            item.state = item.tag == selectedTool.rawValue ? .on : .off
            // Same lock signal as the badge, mirrored into the overflow menu (issue #344) — a
            // narrow window can push the whole tools group into `»`, and that path must show the
            // same thing the toolbar buttons do.
            if let tool = Tool(rawValue: item.tag) {
                item.title = Self.isLocked(tool) ? "\(tool.title) 🔒" : tool.title
            }
        }
        for item in colorMenuItems { item.state = item.tag == selectedColorIndex ? .on : .off }
        // Whichever ladder is live: the stroke width checks by index (the step tool's own index
        // while `.step` is selected — see `displayedSizeIndex` above), the text-size presets by an
        // *exact* value match against `Theme.TextSize.all` (issue #280) — there is no shared index
        // left for a checkmark to key off. Disabled to match the buttons for `.blur`, which has
        // nothing for any of these three rows to do.
        for item in sizeMenuItems {
            item.title = Self.sizeName(item.tag, forText: isTextTool)
            // `sizeControlEnabled` is already true for `.text` (only `.blur` disables it), so this
            // is one flag for both faces, not two conditions accidentally agreeing.
            item.isEnabled = sizeControlEnabled
            item.state = isTextTool
                ? (Theme.TextSize.all.indices.contains(item.tag) && selectedTextSize == Theme.TextSize.all[item.tag] ? .on : .off)
                : (item.tag == displayedSizeIndex ? .on : .off)
        }
    }

    // MARK: - Actions

    /// Both a toolbar button and its overflow-menu mirror carry the choice in `tag`.
    private func tag(of sender: Any) -> Int? {
        if let control = sender as? NSControl { return control.tag }
        if let item = sender as? NSMenuItem { return item.tag }
        return nil
    }

    @objc private func toolTapped(_ sender: Any) {
        guard let raw = tag(of: sender), let tool = Tool(rawValue: raw) else { return }
        // A locked Pro tool (issue #344, step 4): open the paywall and leave the current tool
        // selected — clicking a lock is a purchase prompt, not a tool switch.
        if let feature = tool.proFeature, Self.isLocked(tool) {
            EditorAccess.promptToUnlock(feature)
            return
        }
        selectTool(tool)
        callbacks.onTool?(tool)
    }

    @objc private func colorTapped(_ sender: Any) {
        guard let index = tag(of: sender), Theme.Annotation.all.indices.contains(index) else { return }
        selectColor(index)
        callbacks.onColor?(Theme.Annotation.all[index])
    }

    /// Fires from a stroke-width button OR a size-item overflow-menu row (both carry an index tag
    /// 0...2). Which ladder that index means depends on the live tool (issue #280): the buttons
    /// themselves are hidden for `.text` (see `refreshChrome`), but the overflow menu's three rows
    /// still reach here regardless of tool, since a narrow window can push the whole size item into
    /// the `»` menu no matter which face it is currently wearing.
    @objc private func sizeTapped(_ sender: Any) {
        guard let index = tag(of: sender) else { return }
        handleSizeSelection(index)
    }

    /// Resolves what an index (from a toolbar button or an overflow-menu row) means for the size
    /// item, keyed off `selectedTool` exactly the way `refreshChrome` keys the group's chrome off
    /// it — three destinations, not two, as of issue #277: the text tool's continuous size, the
    /// step tool's own ladder index, or the shape tools' shared one. `.blur` is a deliberate no-op:
    /// its control is disabled and hidden from real interaction (see `refreshChrome`), and this is
    /// the defensive twin of that — a synthetic press (the overflow menu's rows stay reachable
    /// regardless of tool; see this method's caller) must not silently change a stroke width `.blur`
    /// has nothing to apply it to. Shared by the real tap handler above and
    /// `simulateSizeTapForTesting` below, so a test exercises the exact same routing a click would.
    private func handleSizeSelection(_ index: Int) {
        // Validated against whichever ladder the live destination actually subscripts, not one
        // shared bounds check against `Theme.Stroke.all` — issue #280 uncoupled the text ladder
        // from it, so nothing keeps the two arrays' lengths equal any more. Same per-ladder guard
        // `refreshChrome` already uses before its own `Theme.TextSize.all[item.tag]` read.
        switch selectedTool {
        case .text:
            guard Theme.TextSize.all.indices.contains(index) else { return }
            selectTextSize(Theme.TextSize.all[index])
            callbacks.onTextSize?(selectedTextSize)
        case .step:
            guard Theme.Stroke.all.indices.contains(index) else { return }
            selectStepSize(index)
            callbacks.onStepSize?(index)
        case .blur:
            break
        default:
            guard Theme.Stroke.all.indices.contains(index) else { return }
            selectSize(index)
            callbacks.onSize?(index)
        }
    }

    /// The text-size stepper's `action` — see `makeTextSizeControl`'s doc comment for why the field
    /// commits through the delegate instead.
    @objc private func textSizeStepperChanged(_ sender: NSStepper) {
        selectTextSize(CGFloat(sender.doubleValue))
        callbacks.onTextSize?(selectedTextSize)
    }

    /// Fires when the text-size field resigns first responder for any reason — Return, Tab, or a
    /// click elsewhere — which is exactly "the user is done typing a value" (see
    /// `makeTextSizeControl`'s doc comment). A non-numeric or empty string leaves the size
    /// unchanged rather than falling back to a default: the user's existing choice is a more honest
    /// answer to "what did they mean" than silently resetting to medium.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === textSizeControl?.field else { return }
        let value = Self.parseTextSize(field.stringValue) ?? selectedTextSize
        selectTextSize(value)
        callbacks.onTextSize?(selectedTextSize)
    }

    /// Parses a typed size, image pixels. Whole numbers only — `Theme.TextSize.all` and the
    /// stepper's own increment are both whole pixels, and a field that echoed back "44.0" for a
    /// value the user typed as "44" would look like it silently changed something. Rounds rather
    /// than rejecting a fractional value: "44.7" clearly means a size near 44.7, not "ignore me" —
    /// but the *stored* size still has to be a whole number, or `refreshChrome`'s displayed
    /// `Int(selectedTextSize.rounded())` would show 45 while 44.7 is what is actually in effect, and
    /// the value could never match a preset's exact-value checkmark. `Double(_:)` rather than a
    /// `NumberFormatter` bound to the field: this also has to parse the exact same string from
    /// `simulateTextSizeTypedForTesting` below, without constructing a live `NSTextField` to run a
    /// formatter against.
    private static func parseTextSize(_ text: String) -> CGFloat? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)) else { return nil }
        return CGFloat(value.rounded())
    }

    /// Applies `tool` to the toolbar's own selection chrome and records it as the last used tool
    /// when remembering is on (issue #203) — record on the change itself, not on window close, since
    /// a capture that ends in ⌘C closes the window before any "on close" hook would run. Split out of
    /// `toolTapped` so the test-support entry point below exercises this exact logic instead of a
    /// re-described copy of it.
    private func selectTool(_ tool: Tool) {
        selectedTool = tool
        refreshChrome()
        if SettingsStore.rememberLastToolAndStyle { SettingsStore.lastUsedTool = tool }
    }

    /// Same split as `selectTool` above, for the colour well.
    private func selectColor(_ index: Int) {
        selectedColorIndex = index
        refreshChrome()
        if SettingsStore.rememberLastToolAndStyle { SettingsStore.lastUsedColorIndex = index }
    }

    /// Same split as `selectTool` above, for the stroke-width ladder. The shape tools' shared index
    /// only, as of issues #280 and #277 — see `selectedSizeIndex`'s own comment for why neither the
    /// text tool nor the step tool shares this index any more.
    private func selectSize(_ index: Int) {
        selectedSizeIndex = index
        refreshChrome()
        if SettingsStore.rememberLastToolAndStyle { SettingsStore.lastUsedSizeIndex = index }
    }

    /// Same split as `selectTool` above, for the text tool's continuous size — set by the field,
    /// the stepper, or a preset picked from the overflow menu while `.text` is selected (issue
    /// #280). Clamps here, not only at the call sites, so every route into this property (including
    /// a future one) gets the same guarantee for free.
    private func selectTextSize(_ value: CGFloat) {
        selectedTextSize = AnnotationStyle.clampedTextSize(value)
        refreshChrome()
        if SettingsStore.rememberLastToolAndStyle { SettingsStore.lastUsedTextSize = selectedTextSize }
    }

    /// Same split as `selectSize` above, for the step tool's own ladder index (issue #277). A
    /// separate method rather than a parameter on `selectSize` — the two write to different
    /// `SettingsStore` keys and different in-memory properties, so folding them into one method
    /// with a branch would just move the `switch` in `handleSizeSelection` here instead of removing
    /// it.
    private func selectStepSize(_ index: Int) {
        selectedStepSizeIndex = index
        refreshChrome()
        if SettingsStore.rememberLastToolAndStyle { SettingsStore.lastUsedStepSizeIndex = index }
    }

    // MARK: - Test support

    /// Live selection state, for the in-process unit suite asserting a restored tool/colour/size
    /// reaches the toolbar's own chrome, not only `CanvasView` (issue #203) — `selectedTool` and
    /// friends above are otherwise private, and nothing in production code needs to read them back.
    var selectedToolForTesting: Tool { selectedTool }
    /// Built tool buttons in toolbar order — issue #370 selection-chrome tests.
    var toolButtonsForTesting: [NSButton] { toolButtons }
    /// The tools group's view-based toolbar item view (issue #370 snapshot / layout checks).
    var toolsToolbarItemViewForTesting: NSView? {
        forceBuildItems()
        return items[ItemID.tools]?.view
    }

    var selectedColorIndexForTesting: Int { selectedColorIndex }
    var selectedSizeIndexForTesting: Int { selectedSizeIndex }
    /// The text tool's own remembered size (issue #280) — see `selectedTextSize`'s comment for why
    /// it is independent of `selectedSizeIndexForTesting` above.
    var selectedTextSizeForTesting: CGFloat { selectedTextSize }
    /// The step tool's own remembered ladder index (issue #277) — see `selectedStepSizeIndex`'s
    /// comment for why it is independent of `selectedSizeIndexForTesting` above.
    var selectedStepSizeIndexForTesting: Int { selectedStepSizeIndex }
    /// Whether the size control's buttons are currently enabled — `false` only while `.blur` is
    /// selected (issue #277's "visibly unavailable" half). Reads the first button's `isEnabled`
    /// rather than exposing `sizeControls` itself: every button in the group is kept in lockstep by
    /// `refreshChrome`, so any one of them answers for the whole control, and the test only ever
    /// needs the one fact.
    var sizeControlEnabledForTesting: Bool { sizeControls.first?.button.isEnabled ?? true }

    /// Forces the toolbar's items to exist without a real window (issue #277) — the production
    /// path only builds them lazily, either when `install(in:)` attaches this toolbar to an
    /// `NSWindow` and AppKit asks for them, or eagerly via the private `forceBuildItems()` this
    /// forwards to (used internally so `areEssentialGroupsVisible` can answer the moment
    /// `install(in:)` returns — see that method's comment). A plain `EditorToolbar()` built directly
    /// in a hosted unit test has neither, so `sizeControlEnabledForTesting` above reads empty
    /// `sizeControls` until a test calls this first.
    func forceBuildItemsForTesting() { forceBuildItems() }

    /// Simulates picking `tool`/`index` from the toolbar exactly as a real tap would — the toolbar
    /// has no view hierarchy to click in the hosted unit suite until AppKit actually asks for its
    /// items, so these call the same `select*`/`handleSizeSelection` helpers
    /// `toolTapped`/`colorTapped`/`sizeTapped` call, rather than a re-described copy of that logic
    /// (issue #203).
    func simulateToolTapForTesting(_ tool: Tool) { selectTool(tool) }
    func simulateColorTapForTesting(_ index: Int) { selectColor(index) }
    /// Routes through `handleSizeSelection` exactly like a real button or overflow-menu tap would
    /// (issue #277) — which of the text/step/shape destinations it lands on depends on whichever
    /// tool is selected when the test calls this, same as production.
    func simulateSizeTapForTesting(_ index: Int) { handleSizeSelection(index) }

    /// Simulates typing `text` into the size field and tabbing/clicking away (issue #280) — calls
    /// the same parser and `select*` helper `controlTextDidEndEditing` calls, rather than
    /// constructing a live `NSTextField` to run the real delegate callback against in the hosted
    /// unit suite.
    func simulateTextSizeTypedForTesting(_ text: String) {
        let value = Self.parseTextSize(text) ?? selectedTextSize
        selectTextSize(value)
        callbacks.onTextSize?(selectedTextSize)
    }

    /// Simulates one stepper click by `AnnotationStyle.textSizeStep` in `direction`'s sign, exactly
    /// as `textSizeStepperChanged` would from a real click (issue #280).
    func simulateTextSizeStepForTesting(direction: Int) {
        let delta = AnnotationStyle.textSizeStep * CGFloat(direction >= 0 ? 1 : -1)
        selectTextSize(selectedTextSize + delta)
        callbacks.onTextSize?(selectedTextSize)
    }

    /// Simulates picking the preset at `index` in `Theme.TextSize.all` from the size item's
    /// overflow menu while `.text` is selected — the same route `sizeTapped` takes for a menu tap in
    /// that state (issue #280).
    func simulateTextSizePresetForTesting(_ index: Int) {
        guard Theme.TextSize.all.indices.contains(index) else { return }
        selectTextSize(Theme.TextSize.all[index])
        callbacks.onTextSize?(selectedTextSize)
    }

    @objc private func undoTapped() { callbacks.onUndo?() }
    @objc private func redoTapped() { callbacks.onRedo?() }
    @objc private func copyTapped() { callbacks.onCopy?() }
    @objc private func saveTapped() { callbacks.onSave?() }
}

/// The lock badge overlaid on a Pro tool's button (`makeLockBadge`) — an `NSImageView`, and
/// therefore an `NSControl` subclass that would otherwise participate in AppKit's own hit-testing.
/// It sits 11x11 in the button's bottom-right corner, well inside the button's 28x28 bounds, so a
/// click landing in that corner hit-tests to the badge instead of the `NSButton` beneath it — and
/// the badge has no target/action of its own, so `NSResponder`'s default `mouseDown(_:)` just
/// consumes the click and does nothing with it. That click is the *only* gesture a locked tool has
/// (it has to reach `toolTapped` → `EditorAccess.promptToUnlock`), so a swallowed corner click is a
/// real, reachable dead zone on every Pro tool's button, not a theoretical one (issue #349's
/// "suspected secondary").
///
/// `hitTest(_:)` returning `nil` unconditionally is what removes it from that path: AppKit then
/// walks past the badge to the button underneath for every point, exactly as if the badge weren't
/// a control at all. It stays fully visible and fully addressable by VoiceOver / XCUITest, since
/// accessibility hit-testing is a separate tree from `NSView.hitTest(_:)` — only the mouse-click
/// path changes.
private final class LockBadgeView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Container for one toolbar group. Its only job is to forward appearance changes: the group's
/// controls paint their own selection chrome from `Theme` colours, which must be re-resolved when
/// the system flips between light and dark (the floating pill did this in
/// `viewDidChangeEffectiveAppearance` too).
///
/// Accessibility: not itself an element — children (the tool/colour/stroke buttons) must remain
/// individually addressable by XCUITest via their `accessibilityIdentifier`s.
private final class ToolbarGroupView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func isAccessibilityElement() -> Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}
