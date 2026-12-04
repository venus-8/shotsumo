import Foundation

// PAID_SURFACE gate: with the flag off the app is free and ungated, so there is nothing to decide
// and this file compiles out. See project.yml's PAID_SURFACE comment.
#if PAID_SURFACE

/// The one place that answers "is this person entitled to ShotSumo Pro".
///
/// 2.0 ships **freemium** (issue #344): capture, the markup tools, undo/redo, ⌘C and a PNG ⌘S are
/// free forever, and the subscription buys Pixelate, Step, Spotlight and the AVIF/HEIC save
/// formats. There is therefore no single gate at the entry point of the capture pipeline any more
/// — `AppController.capture(_:)` does not reach this type at all. Every check arrives through
/// `EditorAccess` (`Sources/Editor/EditorAccess.swift`), the one seam the editor may ask through,
/// and it asks **synchronously, per feature**, at the moment a locked tool is clicked or a locked
/// save format is used.
///
/// There are three ways this reads as entitled:
///
/// - an **active subscription or trial** — `ProEntitlement`, resolved from StoreKit's verified
///   transactions. The free trial *is* the subscription's introductory offer, so a user in their
///   trial holds a normal active entitlement and needs no separate bookkeeping here;
/// - a **grandfathered pre-2.0 install** — `OriginalPurchase`, resolved from Apple's signed app
///   transaction (issue #126);
/// - and a third that is not a way of being entitled at all: **we could not confirm anything**, and
///   Pro is available anyway. `OriginalPurchase.Verdict.unresolved` maps to `.unverified` here.
///
/// Both mirrors are synchronous `UserDefaults` reads of verified StoreKit state, so a check cannot
/// block, fail or hit the network on the path a user actually presses a toolbar button on.
///
/// **The gate fails open.** A missing or unreadable receipt used to lock the app; it now unlocks
/// it. The two failures are not symmetric: an entitled user who cannot get in is a guideline 3.1.1
/// rejection and a 1.x customer shut out of an app they already had — neither undoable — while
/// revenue leaked to someone we failed to verify can be tightened up in a later version. Owner
/// decision, 2026-09-03; the reasoning in full is in `OriginalPurchase`. The paywall is therefore
/// shown only to a user we positively know is not entitled. Issue #228 owns that decision — do not
/// tighten it from here.
///
/// **There is deliberately no bounded wait in this type** (issue #350). The pre-#344 capture gate
/// had an async `requireAccess()` that polled the launch-time resolution for up to three seconds,
/// because a hotkey press was a one-shot decision: whatever the gate answered at that instant was
/// what the user got, and there was nothing to revisit it. Freemium has the opposite shape. A
/// check is cheap, synchronous and re-run constantly, and a late verdict is delivered by
/// `proEntitlementDidChange` → `EditorAccess.accessDidChangeNotification`, which repaints the
/// locked-tool chrome in every already-open editor window with no relaunch. Blocking a toolbar
/// repaint for three seconds to pre-empt a notification that is already wired up would be strictly
/// worse, so the wait was deleted rather than left in place unused and describing a guarantee the
/// code no longer made.
@MainActor
enum AccessGate {

    // No logger here any more: the only lines this type ever emitted came from `requireAccess()`,
    // deleted with the capture gate (issue #350). Every other file in this directory declares its
    // own `Logger` on the same `app.shotsumo`/`purchase` subsystem and category.

    /// Why Pro is unlocked, for the log line and for the Preferences wording.
    enum Access: String {
        /// An active subscription, which includes an active free trial.
        case subscription
        /// Installed before 2.0 — free forever (issue #126).
        case earlyInstall
        /// Nothing could be confirmed — no verified entitlement, and no readable verdict on when
        /// this install arrived. Pro is available regardless; this case exists so that the log line
        /// and the Preferences wording can say so instead of claiming a purchase nobody made.
        case unverified
    }

    // MARK: - Reading

    /// The unlock reason, or `nil` when Pro is locked. Synchronous and total.
    ///
    /// `nil` means only one thing — a *determined* "not entitled". Every failure to find out
    /// arrives here as `.unverified` instead, which is non-`nil` and therefore open.
    nonisolated static var access: Access? {
        #if DEBUG
        if isBypassedForTesting { return .subscription }
        #endif
        return access(hasSubscription: ProEntitlement.isActive, earlyInstall: OriginalPurchase.verdict)
    }

    /// The composition rule as the app runs it, lifted out of the two mirrors so it can be
    /// exercised without StoreKit and without the app's own preferences — the same reason
    /// `ProEntitlement.resolve(from:)` is pure. (The unit suite runs *inside* a real ShotSumo
    /// process with `isBypassedForTesting` set, so the property above is not a thing it can
    /// meaningfully assert; this is.)
    ///
    /// Subscription wins ties. A subscriber who is also an early user is shown as a subscriber,
    /// because that is what they will see billed and what Preferences must let them manage.
    nonisolated static func access(
        hasSubscription: Bool,
        earlyInstall verdict: OriginalPurchase.Verdict
    ) -> Access? {
        if hasSubscription { return .subscription }
        switch verdict {
        case .grandfathered: return .earlyInstall
        case .unresolved: return .unverified
        case .notGrandfathered: return nil
        }
    }

    /// Whether Pro is usable right now. This is what `EditorAccess` and `PurchaseManager` read, and
    /// `.unverified` counts — an unverified user has access, which is the whole point of failing
    /// open.
    nonisolated static var isUnlocked: Bool { access != nil }

    // MARK: - Testing

    #if DEBUG
    /// **Debug builds only** — compiled out of Release, so a shipped binary has no launch-argument
    /// or preference route past the gate (App Review guideline 2.3.1).
    ///
    /// Set by `AppDelegate` when an `--uitest-*` flag or the unit-test host is detected. Those two
    /// processes deliberately never call `PurchaseManager.start()`, so without this the gate would
    /// have no resolved state to consult and would lock every Pro feature under test. See
    /// `AppDelegate` for the same reasoning applied to the hotkeys and the single-instance
    /// hand-off.
    nonisolated(unsafe) static var isBypassedForTesting = false
    #endif
}

#endif
