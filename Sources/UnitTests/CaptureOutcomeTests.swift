import XCTest

@testable import ShotSumo

/// The two pure mappings behind `ScreenCapture.CaptureOutcome` — the pieces of the capture
/// pipeline that can be asserted without a window server.
///
/// `captureOutcome(forCancelReason:)` is the one piece of real logic introduced by issue #159's
/// `CaptureOutcome` type. Everything else the issue added is a plain enum with nothing to test;
/// this mapping is the exception, and it is exactly the kind of thing that regresses silently: get
/// `.noDisplays` wrong and a genuine capture failure goes back to reading as a cancelled
/// screenshot, which is the bug the issue exists to fix.
///
/// `failureReason(forFrozen:of:)` is issue #248's rule that an interactive capture is all-or-nothing
/// across displays. It regresses just as quietly, and in a way no single-display machine can show:
/// a freeze that came back short used to be handed to the overlay, which then covered the displays
/// that froze and left the rest live under no scrim.
final class CaptureOutcomeTests: XCTestCase {
    func testDeliberateCancelReasonsStaySilent() {
        let deliberateReasons: [CaptureCancelReason] = [.escape, .rightClick, .clickWithoutDrag, .noWindowUnderCursor]
        for reason in deliberateReasons {
            guard case .cancelled = InteractiveCapture.captureOutcome(forCancelReason: reason) else {
                XCTFail("\(reason) should map to .cancelled, not a failure")
                continue
            }
        }
    }

    func testNoDisplaysReasonIsTreatedAsFailureNotACancel() {
        guard case .failed(let reason) = InteractiveCapture.captureOutcome(forCancelReason: .noDisplays) else {
            XCTFail(".noDisplays should map to .failed, not a silent cancel")
            return
        }
        XCTAssertEqual(reason, .noDisplaysAvailable)
    }

    func testAFreezeThatCoveredEveryDisplayIsNotAFailure() {
        XCTAssertNil(InteractiveCapture.failureReason(forFrozen: 1, of: 1))
        XCTAssertNil(InteractiveCapture.failureReason(forFrozen: 3, of: 3))
    }

    func testAPartialFreezeIsADisplayFailureNotASuccess() {
        XCTAssertEqual(InteractiveCapture.failureReason(forFrozen: 1, of: 2), .displayUnavailable)
        XCTAssertEqual(InteractiveCapture.failureReason(forFrozen: 2, of: 3), .displayUnavailable)
    }

    /// Nothing frozen keeps the older, blunter reason: its alert already says "any display", which
    /// is the true statement in this case and the wrong one for a partial freeze.
    func testNothingFrozenReportsNoDisplaysAvailable() {
        XCTAssertEqual(InteractiveCapture.failureReason(forFrozen: 0, of: 2), .noDisplaysAvailable)
        // No attached displays at all — `ScreenGeometry.current()` came back empty.
        XCTAssertEqual(InteractiveCapture.failureReason(forFrozen: 0, of: 0), .noDisplaysAvailable)
    }
}
