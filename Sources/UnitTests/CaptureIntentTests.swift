import XCTest

@testable import ShotSumo

/// Issue #324's whole contribution to the capture pipeline's *data*, as opposed to its UI, is one
/// value (`CaptureIntent`) riding along two existing enums; issue #342 gave `SelectionOutcome.window`
/// the same payload. Neither `SelectionOverlayView`/`SelectionOverlayController` (no window server
/// here) nor the ⌘C/⌘S key monitor (an `NSEvent` local monitor, same problem) can be exercised in
/// this target, so what is actually testable is that the intent survives the two hops it has to
/// make: out of `SelectionOutcome.region`/`SelectionOutcome.window` and out of
/// `ScreenCapture.CaptureOutcome.image`. Trivial in isolation, but exactly the kind of trivial that
/// regresses silently — a copy-paste of the wrong case at either site would still compile and would
/// still look right in a screenshot of the editor opening, since `.editor` is also the default
/// everywhere else.
final class CaptureIntentTests: XCTestCase {
    private static let allIntents: [CaptureIntent] = [.editor, .copy, .save]

    func testSelectionOutcomeRegionCarriesTheCommittedIntent() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        for intent in Self.allIntents {
            let outcome = SelectionOutcome.region(displayID: 1, selectionInScreenPoints: rect, intent: intent)
            guard case .region(let displayID, let selection, let carried) = outcome else {
                XCTFail("expected .region for intent \(intent)")
                continue
            }
            XCTAssertEqual(displayID, 1)
            XCTAssertEqual(selection, rect)
            XCTAssertEqual(carried, intent)
        }
    }

    func testSelectionOutcomeWindowCarriesTheCommittedIntent() {
        let pick = PickableWindow(
            windowID: 1,
            frame: CGRect(x: 0, y: 0, width: 200, height: 100),
            appName: "Fixture",
            title: nil
        )
        for intent in Self.allIntents {
            let outcome = SelectionOutcome.window(pick, intent: intent)
            guard case .window(let carriedPick, let carried) = outcome else {
                XCTFail("expected .window for intent \(intent)")
                continue
            }
            XCTAssertEqual(carriedPick, pick)
            XCTAssertEqual(carried, intent)
        }
    }

    func testCaptureOutcomeImageCarriesTheIntentAlongsideTheCapturedImageNotInsideIt() throws {
        let image = try makeFixtureImage(width: 4, height: 4)
        let captured = ScreenCapture.CapturedImage(image: image, scale: 2)
        for intent in Self.allIntents {
            let outcome = ScreenCapture.CaptureOutcome.image(captured, intent: intent)
            guard case .image(let carriedImage, let carriedIntent) = outcome else {
                XCTFail("expected .image for intent \(intent)")
                continue
            }
            XCTAssertEqual(carriedIntent, intent)
            // Same scale travels unchanged — the intent is a sibling value, not something folded
            // into `CapturedImage` (see that type's own doc comment for why it must stay that way).
            XCTAssertEqual(carriedImage.scale, 2)
        }
    }
}
