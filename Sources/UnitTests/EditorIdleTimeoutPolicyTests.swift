import XCTest

@testable import ShotSumo

/// `EditorIdleTimeoutPolicy` — the pure decision behind issue #283's editor auto-close, asserted
/// with injected dates rather than a real `Timer`. This is deliberately the whole of what the issue
/// asks a unit test to cover ("the decision, not the `Timer` itself"): `EditorWindowController`'s own
/// scheduling needs a live window/run loop and is exercised by hand instead, the same way this
/// repo already treats `Timer`-adjacent production code (see `DeadlineTests` for `withDeadline`).
final class EditorIdleTimeoutPolicyTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - `.never`

    /// `.never` (`SettingsStore.EditorIdleCloseInterval.never.seconds` is `nil`) must answer `.none`
    /// forever — no warning, no close, at any elapsed time — which is what "installs no timer at
    /// all" actually means once the decision is asked anyway.
    func testNeverIntervalAlwaysAnswersNone() {
        let policy = EditorIdleTimeoutPolicy(interval: nil)
        for elapsed: TimeInterval in [0, 60, 3600, 999_999] {
            XCTAssertEqual(
                policy.outcome(lastInteraction: epoch, now: epoch.addingTimeInterval(elapsed)),
                .none,
                "elapsed \(elapsed)s"
            )
        }
        XCTAssertNil(policy.fireDates(from: epoch))
    }

    // MARK: - `.none` / `.warn` / `.close` boundaries

    /// Well inside the interval, comfortably before the one-minute warning window — the common case
    /// for the whole time someone is actively working.
    func testWellInsideTheIntervalAnswersNone() {
        let policy = EditorIdleTimeoutPolicy(interval: 15 * 60)
        XCTAssertEqual(policy.outcome(lastInteraction: epoch, now: epoch), .none, "the instant of interaction itself")
        XCTAssertEqual(
            policy.outcome(lastInteraction: epoch, now: epoch.addingTimeInterval(10 * 60)),
            .none,
            "10 of 15 minutes idle, still outside the warning window"
        )
    }

    /// The exact instant the one-minute warning window opens — issue #283's "one minute before the
    /// deadline the window shows the existing HUD" — must already read `.warn`, not `.none`: a test
    /// one second later would miss this exact boundary being off by one.
    func testTheWarningWindowOpensExactlyOneMinuteBeforeTheDeadline() {
        let policy = EditorIdleTimeoutPolicy(interval: 15 * 60)
        let oneMinuteBeforeDeadline = epoch.addingTimeInterval(14 * 60)
        XCTAssertEqual(policy.outcome(lastInteraction: epoch, now: oneMinuteBeforeDeadline), .warn)

        // A second earlier must still be `.none` — the window opens exactly then, not before.
        XCTAssertEqual(
            policy.outcome(lastInteraction: epoch, now: oneMinuteBeforeDeadline.addingTimeInterval(-1)),
            .none
        )
    }

    /// Anywhere inside the last minute reads `.warn`, right up to (but not including) the deadline
    /// itself.
    func testInsideTheWarningWindowStaysWarnUntilTheDeadline() {
        let policy = EditorIdleTimeoutPolicy(interval: 15 * 60)
        let deadline = epoch.addingTimeInterval(15 * 60)
        for secondsBeforeDeadline: TimeInterval in [59, 30, 1, 0.001] {
            XCTAssertEqual(
                policy.outcome(lastInteraction: epoch, now: deadline.addingTimeInterval(-secondsBeforeDeadline)),
                .warn,
                "\(secondsBeforeDeadline)s before the deadline"
            )
        }
    }

    /// The exact deadline, and anything past it, must read `.close` — a window that slept through
    /// both boundaries has to close on wake rather than sit in `.warn` forever.
    func testTheDeadlineItselfAndAnythingPastItAnswersClose() {
        let policy = EditorIdleTimeoutPolicy(interval: 15 * 60)
        let deadline = epoch.addingTimeInterval(15 * 60)
        XCTAssertEqual(policy.outcome(lastInteraction: epoch, now: deadline), .close, "the deadline instant itself")
        XCTAssertEqual(
            policy.outcome(lastInteraction: epoch, now: deadline.addingTimeInterval(3600)),
            .close,
            "an hour past the deadline (e.g. after the Mac slept through it)"
        )
    }

    // MARK: - `fireDates(from:)`

    /// `warnAt` sits exactly `warningLeadTime` before `closeAt`, both measured from
    /// `lastInteraction` — the same arithmetic `outcome(lastInteraction:now:)` uses internally, kept
    /// in the one place so a scheduler built from these dates can never disagree with the decision.
    func testFireDatesAreOneWarningLeadTimeApart() {
        let policy = EditorIdleTimeoutPolicy(interval: 5 * 60)
        guard let dates = policy.fireDates(from: epoch) else {
            return XCTFail("a real interval must produce fire dates")
        }
        XCTAssertEqual(dates.closeAt.timeIntervalSince(dates.warnAt), EditorIdleTimeoutPolicy.warningLeadTime)
        XCTAssertEqual(dates.warnAt, epoch.addingTimeInterval(5 * 60 - EditorIdleTimeoutPolicy.warningLeadTime))
        XCTAssertEqual(dates.closeAt, epoch.addingTimeInterval(5 * 60))
    }

    /// Every offered interval (`SettingsStore.EditorIdleCloseInterval`, minus `.never`) agrees with
    /// `outcome(lastInteraction:now:)` at both of its own fire dates — the two APIs must never
    /// contradict each other for a real, shipped choice.
    func testFireDatesAgreeWithOutcomeForEveryOfferedInterval() {
        for interval in SettingsStore.EditorIdleCloseInterval.allCases where interval != .never {
            guard let seconds = interval.seconds else {
                return XCTFail("\(interval) must have seconds unless it is .never")
            }
            let policy = EditorIdleTimeoutPolicy(interval: seconds)
            guard let dates = policy.fireDates(from: epoch) else {
                return XCTFail("\(interval) must produce fire dates")
            }
            XCTAssertEqual(policy.outcome(lastInteraction: epoch, now: dates.warnAt), .warn, "\(interval)'s warnAt")
            XCTAssertEqual(policy.outcome(lastInteraction: epoch, now: dates.closeAt), .close, "\(interval)'s closeAt")
        }
    }
}
