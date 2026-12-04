import AppKit
import XCTest

@testable import ShotSumo

/// Revalidating the toolbar's tool selection when Pro access changes mid-session (issues #349,
/// #350) — the bug both issues describe from opposite directions: `refreshAccessChrome()` used to
/// only repaint lock badges, so a tool that became locked while selected kept drawing for the rest
/// of the session (#349), and a tool this window downgraded before the entitlement verdict arrived
/// never recovered once it did (#350).
///
/// `EditorToolbar.revalidatedSelection(live:stored:remembering:isLocked:)` is the pure decision
/// behind `refreshAccessChrome()`, exercised here with a fake `isLocked` predicate — the same seam
/// `resolveRememberedTool` already uses (see `AccessGateTests`), and for the same reason: the
/// hosted test suite's `AccessGate.isBypassedForTesting` makes the live answer always "unlocked",
/// so the lock direction is only assertable through a fake. The recovery direction, on the other
/// hand, needs no fake at all — see the "live instance" section below for why.
///
/// Recovery is deliberately narrow: it only fires when `live == .rectangle` AND `stored` is a
/// **Pro** tool (`Tool.proFeature != nil`) that is now unlocked — the one combination `.rectangle`
/// can mean "a downgrade happened here" rather than "the user picked Rectangle". A first version of
/// this rule recovered whenever `stored` merely differed from `live`, which wrongly pulled a live
/// **free** tool the user had deliberately switched to back toward an unrelated stored Pro tool on
/// any access change — a worse bug than the one being fixed. Several tests below exist specifically
/// to pin that down.
@MainActor
final class EditorToolbarAccessRevalidationTests: XCTestCase {
    private static let rememberKey = "rememberLastToolAndStyle"
    private static let toolKey = "lastUsedTool"

    private var defaults = DefaultsSnapshot()

    // Async form, not `setUpWithError()`/`tearDownWithError()` — same reason as
    // `EditorStyleMemoryTests`: this class is `@MainActor`, and the synchronous overrides run
    // `nonisolated`.
    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        defaults.restore()
    }

    // MARK: - Pure decision: lock direction (#349)

    func testALiveToolThatBecomesLockedFallsBackToRectangle() {
        XCTAssertEqual(
            EditorToolbar.revalidatedSelection(live: .blur, stored: .blur, remembering: true, isLocked: { _ in true }),
            .rectangle,
            "a selected tool that just became locked must fall back the same way a stored one does"
        )
    }

    /// The lock direction does not depend on "remember last tool" at all — a locked selection is
    /// wrong to keep drawing with regardless of whether anything gets persisted.
    func testALiveToolThatBecomesLockedFallsBackEvenWithRememberingOff() {
        XCTAssertEqual(
            EditorToolbar.revalidatedSelection(live: .step, stored: .rectangle, remembering: false, isLocked: { _ in true }),
            .rectangle,
            "the lock fallback must not be gated on rememberLastToolAndStyle"
        )
    }

    /// Lock takes priority over recovery: if the live tool itself just became locked, that is the
    /// answer, even when some other remembered tool is unlocked and would otherwise win a recovery.
    func testLockTakesPriorityOverARecoverableRememberedTool() {
        let stepIsLocked: (Tool) -> Bool = { $0 == .blur }
        XCTAssertEqual(
            EditorToolbar.revalidatedSelection(live: .blur, stored: .step, remembering: true, isLocked: stepIsLocked),
            .rectangle,
            "a newly-locked live selection must fall back to .rectangle, not sideways to an unlocked remembered tool"
        )
    }

    // MARK: - Pure decision: recovery direction (#350)

    func testARememberedProToolIsRecoveredOnceItUnlocks() {
        XCTAssertEqual(
            EditorToolbar.revalidatedSelection(live: .rectangle, stored: .blur, remembering: true, isLocked: { _ in false }),
            .blur,
            "a selection downgraded before the verdict arrived must recover once the remembered tool unlocks"
        )
    }

    func testRecoveryDoesNotFireWithRememberingOff() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .rectangle, stored: .blur, remembering: false, isLocked: { _ in false }),
            "with remembering off, the stored tool never selected the live one in the first place — nothing to recover"
        )
    }

    /// The remembered tool being unlocked is necessary, not just its mismatch with `live` — a
    /// still-locked remembered tool must not be recovered into (`resolveRememberedTool` would fall
    /// it back to `.rectangle`, which already equals `live` here, so there is nothing to change).
    func testARememberedProToolStillLockedIsNotRecovered() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .rectangle, stored: .blur, remembering: true, isLocked: { $0 == .blur }),
            "a remembered tool that is still locked must not be recovered into"
        )
    }

    // MARK: - Pure decision: no-op cases — recovery must not overreach

    /// A live tool that already agrees with what's stored obviously has nothing to recover into —
    /// the baseline sanity check before the sharper distinctions below.
    func testNoChangeWhenTheLiveSelectionAlreadyMatchesTheRemembered() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .arrow, stored: .arrow, remembering: true, isLocked: { _ in false }),
            "live already agrees with stored and is unlocked — nothing to revalidate"
        )
    }

    /// The case the first version of this rule got wrong: `live` is a tool the user plainly
    /// *chose* (it is neither `.rectangle` nor locked), and some unrelated tool merely happens to
    /// be `stored`. Recovery must never reach for `live` here, however `stored` compares — only
    /// `live == .rectangle` is ever eligible, because only `.rectangle` can be a downgrade's own
    /// fallback rather than a deliberate pick.
    func testNoChangeForAFreeToolRegardlessOfStoredMismatch() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .ellipse, stored: .arrow, remembering: true, isLocked: { _ in false }),
            "a live tool that is neither .rectangle nor locked is never a downgrade artifact, so it has nothing to recover into"
        )
    }

    /// The same rule, but with a live tool the user chose that happens to be Pro and unlocked —
    /// still no recovery, for the same reason: `live` is not `.rectangle`, so it was never a
    /// candidate for having been downgraded in the first place.
    func testNoChangeForAnUnlockedLiveProToolRegardlessOfStoredMismatch() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .spotlight, stored: .blur, remembering: true, isLocked: { _ in false }),
            "an unlocked, deliberately-selected Pro tool must not be pulled toward some other stored tool"
        )
    }

    /// The distinction the coordinator called out explicitly: `live == .rectangle` alone is not
    /// enough — `stored` must be a **Pro** tool too, or there is nothing that could have been
    /// downgraded. A `stored` **free** tool (including `.rectangle` itself) paired with a live
    /// `.rectangle` is indistinguishable from "the user is simply on Rectangle", and must stay
    /// exactly that — never treated as a recoverable downgrade.
    func testALiveRectangleWithAFreeStoredToolIsNotTreatedAsADowngrade() {
        XCTAssertNil(
            EditorToolbar.revalidatedSelection(live: .rectangle, stored: .arrow, remembering: true, isLocked: { _ in false }),
            "a free stored tool was never gated, so .rectangle next to it is an ordinary selection, not a downgrade to undo"
        )
    }

    // MARK: - Live instance: recovery needs no fake predicate

    /// The hosted unit suite's `AccessGate.isBypassedForTesting` makes `EditorToolbar.isLocked`
    /// (and therefore `refreshAccessChrome()`'s real, non-injected default) answer "unlocked" for
    /// every tool — which is exactly what a live instance needs to prove the **recovery** direction
    /// without any fake: force the toolbar's live selection away from the remembered one
    /// (`setSelectedTool`, the same chrome-only setter the XCUITest bridge uses, so nothing gets
    /// persisted), leave `SettingsStore.lastUsedTool` pointing at a Pro tool, and confirm
    /// `refreshAccessChrome()` — the real, wired method `EditorWindowController` calls on every
    /// access-change notification — brings the selection back on its own.
    func testRefreshAccessChromeRecoversALiveInstanceOnceAccessIsResolved() {
        defaults.set(Self.rememberKey, true)
        defaults.set(Self.toolKey, Tool.blur.rawValue)

        let toolbar = EditorToolbar()
        // Simulate the window-open downgrade #350 describes: the selection landed on `.rectangle`
        // (e.g. the property initializer ran before the verdict resolved) while the remembered
        // tool in `SettingsStore` is still the Pro one. `setSelectedTool` never touches
        // `SettingsStore`, so the mismatch this recreates is exactly the one a real downgrade
        // leaves behind.
        toolbar.setSelectedTool(.rectangle)
        XCTAssertEqual(toolbar.selectedToolForTesting, .rectangle)

        let revalidated = toolbar.refreshAccessChrome()

        XCTAssertEqual(revalidated, .blur, "refreshAccessChrome() must report the recovered tool so EditorWindowController can push it into CanvasView.currentTool")
        XCTAssertEqual(toolbar.selectedToolForTesting, .blur)
        XCTAssertEqual(SettingsStore.lastUsedTool, .blur, "recovering via selectTool() must not disturb the persisted value it just agreed with")
    }

    /// The mirror image: remembering off means `refreshAccessChrome()` must leave a mismatched
    /// selection alone — nothing to recover, per `testRecoveryDoesNotFireWithRememberingOff` above,
    /// now asserted through the live wired method instead of the pure function directly.
    func testRefreshAccessChromeLeavesTheSelectionAloneWhenNotRemembering() {
        defaults.set(Self.rememberKey, false)
        defaults.set(Self.toolKey, Tool.blur.rawValue)

        let toolbar = EditorToolbar()
        toolbar.setSelectedTool(.rectangle)

        XCTAssertNil(toolbar.refreshAccessChrome())
        XCTAssertEqual(toolbar.selectedToolForTesting, .rectangle)
    }

    /// The ordinary case: a selection that already agrees with what's remembered, and nothing
    /// locked, must report no change at all.
    func testRefreshAccessChromeReturnsNilWhenTheSelectionIsAlreadyValid() {
        defaults.set(Self.rememberKey, true)
        defaults.set(Self.toolKey, Tool.rectangle.rawValue)

        let toolbar = EditorToolbar()
        XCTAssertEqual(toolbar.selectedToolForTesting, .rectangle)

        XCTAssertNil(toolbar.refreshAccessChrome())
        XCTAssertEqual(toolbar.selectedToolForTesting, .rectangle)
    }
}
