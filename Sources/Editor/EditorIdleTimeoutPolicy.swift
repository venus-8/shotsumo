import Foundation

/// The pure decision behind the editor's idle auto-close (issue #283): given how long a window has
/// sat since its last interaction and the configured idle interval, what should happen right now.
///
/// Deliberately has no `Timer`, no `Date()` of its own, and no side effects — `EditorWindowController`
/// owns all of the scheduling (see its `scheduleIdleTimeout()`/`evaluateIdleTimeout()`), and this is
/// the one piece a unit test can drive with injected dates instead of a real clock, per the issue's
/// own "done when" checklist ("a unit test covers the timeout policy — the decision, not the
/// `Timer` itself").
///
/// The clock this measures is **idle time, not age**: `lastInteraction` is reset by
/// `EditorWindowController.noteInteraction()` on every stroke, tool/colour/size change, keystroke
/// and window-activation — never by when the window first opened. A window still being annotated at
/// minute sixteen must not close just because it has existed for fifteen.
struct EditorIdleTimeoutPolicy: Equatable {
    /// What the policy says a window should do, evaluated at some instant.
    enum Outcome: Equatable {
        /// Neither deadline has been reached yet — nothing to do.
        case none
        /// Inside the last `warningLeadTime` before the close deadline: show the "closing in 1
        /// minute" HUD.
        case warn
        /// The idle deadline has passed: close the window.
        case close
    }

    /// One minute, per the issue's "one minute before the deadline". Every offered interval
    /// (5/15/30/60 minutes) is comfortably longer than this, so the warning window and the close
    /// deadline never overlap or invert.
    static let warningLeadTime: TimeInterval = 60

    /// How long a window may sit idle before closing, in seconds. `nil` means `Never` — the
    /// `EditorIdleCloseInterval.never` case in `SettingsStore` maps to this, and it is the one value
    /// for which this policy installs no timeout at all.
    let interval: TimeInterval?

    /// - Parameters:
    ///   - lastInteraction: the instant the idle clock was last reset to.
    ///   - now: injected rather than read from `Date()` internally, so a test can assert the exact
    ///     boundary instants (one second either side of a deadline) without a real clock in sight.
    func outcome(lastInteraction: Date, now: Date) -> Outcome {
        guard let interval else { return .none }
        let idleFor = now.timeIntervalSince(lastInteraction)
        guard idleFor < interval else { return .close }
        guard idleFor >= interval - Self.warningLeadTime else { return .none }
        return .warn
    }

    /// The two absolute instants a scheduler should arm from `lastInteraction`: `warnAt` for the HUD,
    /// `closeAt` for the actual close. `nil` when `interval` is `nil` (`Never`) — nothing to arm.
    ///
    /// Kept alongside `outcome(lastInteraction:now:)` rather than left for the caller to derive by
    /// hand, so the "`interval` minus `warningLeadTime`" arithmetic exists in exactly one place —
    /// the scheduler and the decision must never disagree about where the boundary sits.
    func fireDates(from lastInteraction: Date) -> (warnAt: Date, closeAt: Date)? {
        guard let interval else { return nil }
        return (
            warnAt: lastInteraction.addingTimeInterval(interval - Self.warningLeadTime),
            closeAt: lastInteraction.addingTimeInterval(interval)
        )
    }
}
