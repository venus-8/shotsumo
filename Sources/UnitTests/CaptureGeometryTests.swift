import CoreGraphics
import XCTest

@testable import ShotSumo

/// `CaptureGeometry`'s pure conversions — the arithmetic that turns a rectangle the user dragged
/// with the mouse into a crop out of a captured framebuffer.
///
/// Worth its own suite because these are the functions where being wrong does not look wrong. A
/// mixed-up coordinate space produces a plausible screenshot of the wrong part of the display; a
/// scale taken from the wrong source is exact at the left edge and drifts by tens of pixels at the
/// right. Neither fails loudly, and neither is reachable from the other suites: `LastRegionTests`
/// exercises `cropRect` through the repeat-region feature, but the conversions underneath it — the
/// CoreGraphics↔AppKit flip in particular, whose only other record is a comment in
/// `CaptureGeometry.swift` — have never been asserted anywhere.
///
/// Every function under test is `nonisolated` and pure, so nothing here needs a window server, a
/// display, or the Screen Recording grant: the numbers are the ones written down in that file's
/// header, measured on a real dual-display setup on 2026-08-27.
final class CaptureGeometryTests: XCTestCase {

    // MARK: - CoreGraphics global → AppKit global

    /// The exact dual-display measurement recorded in `CaptureGeometry.swift`'s header: a secondary
    /// panel above and left of the built-in one, where the two conventions disagree in *both* axes.
    /// CoreGraphics reported it at `(-560, -1440, 2560, 1440)`; `NSScreen` reported
    /// `(-560, 956, 2560, 1440)`. The menu-bar display is 956 points tall.
    func testTheMeasuredDualDisplayConversionStillHolds() {
        let coreGraphics = CGRect(x: -560, y: -1440, width: 2560, height: 1440)

        let appKit = CaptureGeometry.appKitGlobalRect(
            fromCoreGraphicsGlobal: coreGraphics,
            menuBarDisplayHeightInPoints: 956
        )

        XCTAssertEqual(appKit, CGRect(x: -560, y: 956, width: 2560, height: 1440))
    }

    /// The menu-bar display itself is the anchor of both spaces, so its own frame must come back as
    /// the origin-anchored rect AppKit reports for it — the conversion's fixed point.
    func testTheMenuBarDisplayMapsToTheOrigin() {
        let coreGraphics = CGRect(x: 0, y: 0, width: 1470, height: 956)

        let appKit = CaptureGeometry.appKitGlobalRect(
            fromCoreGraphicsGlobal: coreGraphics,
            menuBarDisplayHeightInPoints: 956
        )

        XCTAssertEqual(appKit, CGRect(x: 0, y: 0, width: 1470, height: 956))
    }

    /// x is untouched and only y flips, so converting twice returns the original. This is what
    /// catches a "fix" that folds the width into the x term along with the height into the y one.
    func testTheConversionIsItsOwnInverse() {
        let original = CGRect(x: 128, y: -300, width: 640, height: 480)

        let once = CaptureGeometry.appKitGlobalRect(
            fromCoreGraphicsGlobal: original,
            menuBarDisplayHeightInPoints: 956
        )
        let twice = CaptureGeometry.appKitGlobalRect(
            fromCoreGraphicsGlobal: once,
            menuBarDisplayHeightInPoints: 956
        )

        XCTAssertEqual(twice, original)
    }

    // MARK: - AppKit global → screen-local

    /// A display at a negative origin is the case subtracting the origin exists for: a window at
    /// the secondary panel's own top-left must come out at that panel's local coordinates, not at
    /// the negative global ones.
    func testScreenLocalRectSubtractsANegativeScreenOrigin() {
        let screenFrame = CGRect(x: -560, y: 956, width: 2560, height: 1440)
        let global = CGRect(x: -460, y: 1056, width: 400, height: 300)

        let local = CaptureGeometry.screenLocalRect(fromAppKitGlobal: global, screenFrame: screenFrame)

        XCTAssertEqual(local, CGRect(x: 100, y: 100, width: 400, height: 300))
    }

    /// The point form, applied to what `NSEvent.mouseLocation` reports, on the same screen.
    func testScreenLocalPointSubtractsTheSameOrigin() {
        let screenFrame = CGRect(x: -560, y: 956, width: 2560, height: 1440)

        let local = CaptureGeometry.screenLocalPoint(
            fromAppKitGlobal: CGPoint(x: -60, y: 1956),
            screenFrame: screenFrame
        )

        XCTAssertEqual(local, CGPoint(x: 500, y: 1000))
    }

    /// The menu-bar display sits at the origin, so a conversion against it must change nothing —
    /// which is precisely why a missing subtraction goes unnoticed on a single-display machine.
    func testScreenLocalIsAnIdentityOnTheOriginScreen() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1470, height: 956)
        let global = CGRect(x: 40, y: 50, width: 200, height: 100)

        XCTAssertEqual(
            CaptureGeometry.screenLocalRect(fromAppKitGlobal: global, screenFrame: screenFrame),
            global
        )
    }

    // MARK: - Drag → rect

    /// Dragging up and to the left is as valid as down and to the right, and is where a signed
    /// width/height would produce a negative-sized rect that every later step silently rejects.
    func testAnUpLeftDragProducesTheSameRectAsTheOppositeDrag() {
        let downRight = CaptureGeometry.rect(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 340, y: 380))
        let upLeft = CaptureGeometry.rect(from: CGPoint(x: 340, y: 380), to: CGPoint(x: 100, y: 200))

        XCTAssertEqual(upLeft, CGRect(x: 100, y: 200, width: 240, height: 180))
        XCTAssertEqual(upLeft, downRight)
    }

    /// A click with no movement is a legitimate input here — the drag-distance floor that rejects it
    /// lives in the overlay, not in this function, which must simply report an empty rect.
    func testADragOfNoDistanceIsAnEmptyRect() {
        let rect = CaptureGeometry.rect(from: CGPoint(x: 12, y: 34), to: CGPoint(x: 12, y: 34))

        XCTAssertEqual(rect, CGRect(x: 12, y: 34, width: 0, height: 0))
        XCTAssertTrue(rect.isEmpty)
    }

    // MARK: - Pixel rect clamping

    /// The ordinary case: a whole-pixel rect well inside the framebuffer comes back untouched.
    func testAnInteriorPixelRectSurvivesUnchanged() throws {
        let rect = CGRect(x: 100, y: 200, width: 640, height: 480)

        let clamped = try XCTUnwrap(
            CaptureGeometry.integralPixelRect(rect, clampedTo: CGSize(width: 2940, height: 1912))
        )

        XCTAssertEqual(clamped, rect)
    }

    /// Rounding is deliberately *outward*, so a selection that starts and ends mid-pixel keeps every
    /// pixel the user dragged over rather than shaving one off each edge.
    func testSubPixelEdgesRoundOutwardRatherThanToNearest() throws {
        let rect = CGRect(x: 10.4, y: 20.6, width: 100.3, height: 50.1)

        let clamped = try XCTUnwrap(
            CaptureGeometry.integralPixelRect(rect, clampedTo: CGSize(width: 2940, height: 1912))
        )

        XCTAssertEqual(clamped.minX, 10)
        XCTAssertEqual(clamped.minY, 20)
        XCTAssertGreaterThanOrEqual(clamped.maxX, rect.maxX)
        XCTAssertGreaterThanOrEqual(clamped.maxY, rect.maxY)
    }

    /// A selection hanging off the right/bottom edge is clipped to what was actually captured,
    /// rather than handed to `CGImage.cropping(to:)` as an out-of-bounds rect.
    func testARectOverhangingTheFramebufferIsClippedToIt() throws {
        let pixelSize = CGSize(width: 800, height: 600)
        let rect = CGRect(x: 700, y: 500, width: 400, height: 400)

        let clamped = try XCTUnwrap(CaptureGeometry.integralPixelRect(rect, clampedTo: pixelSize))

        XCTAssertEqual(clamped, CGRect(x: 700, y: 500, width: 100, height: 100))
    }

    /// Entirely off the framebuffer is `nil`, not an empty rect: callers must be able to tell
    /// "nothing to crop" apart from "here is a degenerate crop".
    func testARectEntirelyOffTheFramebufferIsRejected() {
        XCTAssertNil(
            CaptureGeometry.integralPixelRect(
                CGRect(x: 900, y: 700, width: 100, height: 100),
                clampedTo: CGSize(width: 800, height: 600)
            )
        )
    }

    /// A sliver thinner than a pixel that survives rounding as a zero-width band is rejected too —
    /// the surviving rect has to be at least 1×1 to be worth cropping.
    func testASliverThatCannotSurviveAsAWholePixelIsRejected() {
        XCTAssertNil(
            CaptureGeometry.integralPixelRect(
                CGRect(x: 0, y: 0, width: 0, height: 40),
                clampedTo: CGSize(width: 800, height: 600)
            )
        )
        XCTAssertNil(
            CaptureGeometry.integralPixelRect(
                CGRect(x: 100, y: 100, width: 20, height: 20),
                clampedTo: .zero
            )
        )
    }

    // MARK: - Scale

    /// The scaled-Retina case the whole "never use `backingScaleFactor`" rule exists for: a
    /// 3024-pixel panel presented as 1470 points is 2.057 pixels per point, not 2.
    func testAScaledRetinaModeIsNotTwo() {
        let scale = CaptureGeometry.pixelScale(pixelWidth: 3024, pointWidth: 1470)

        XCTAssertEqual(scale, 3024.0 / 1470.0, accuracy: 1e-9)
        XCTAssertEqual(scale, 2.057, accuracy: 0.001)
        XCTAssertNotEqual(scale, 2)
    }

    /// A native 2× panel and a 1× panel both come out exactly, with no accumulated error.
    func testUnscaledModesComeOutExactly() {
        XCTAssertEqual(CaptureGeometry.pixelScale(pixelWidth: 2940, pointWidth: 1470), 2)
        XCTAssertEqual(CaptureGeometry.pixelScale(pixelWidth: 1920, pointWidth: 1920), 1)
    }

    /// A missing or nonsensical measurement falls back to 1 rather than producing an infinity or a
    /// zero that would divide through the rest of the pipeline.
    func testADegenerateScaleFallsBackToOne() {
        XCTAssertEqual(CaptureGeometry.pixelScale(pixelWidth: 2940, pointWidth: 0), 1)
        XCTAssertEqual(CaptureGeometry.pixelScale(pixelWidth: 0, pointWidth: 1470), 1)
        XCTAssertEqual(CaptureGeometry.pixelScale(pixelWidth: 2940, pointWidth: -1470), 1)
    }

    // MARK: - Rotation swap (issue #243)

    /// 0° and 180° are both "not rotated" as far as width/height go — a 180° flip is upside down,
    /// not sideways, so it must not swap.
    func testUnrotatedAndUpsideDownDoNotSwap() {
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 0))
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 180))
    }

    /// 90° and 270° are the two orientations `CGDisplayCopyDisplayMode` is believed not to track —
    /// this is the exact case issue #243 exists for.
    func testQuarterTurnsSwap() {
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 90))
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 270))
    }

    /// `CGDisplayRotation` is a `Double`; comparing it to `90`/`270` by exact equality would be
    /// fragile, so a reading a hair off the exact value must still swap.
    func testANearMissRotationStillSwapsWithinTolerance() {
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 90.3))
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 269.7))
    }

    /// macOS is only observed to report 0/90/180/270, but the function normalises defensively
    /// rather than assuming that: a negative reading or one past 360° must resolve exactly as its
    /// normalised equivalent would.
    func testOutOfRangeRotationsNormalizeBeforeComparing() {
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: -270)) // ≡ 90
        XCTAssertTrue(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 450))  // ≡ 90
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: -360)) // ≡ 0
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: 720))  // ≡ 0
    }

    /// A non-finite reading (never observed, but `CGDisplayRotation` is a raw `Double`) must not
    /// swap — the safe default is "trust the mode's own size", not a coin flip on garbage input.
    func testNonFiniteRotationDoesNotSwap() {
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: .nan))
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: .infinity))
        XCTAssertFalse(CaptureGeometry.shouldSwapDimensions(forRotationDegrees: -.infinity))
    }

    // MARK: - pixelLength

    /// The ordinary path: a scaled point measurement rounds to the nearest whole pixel.
    func testPixelLengthRoundsAFiniteValue() {
        XCTAssertEqual(CaptureGeometry.pixelLength(0), 0)
        XCTAssertEqual(CaptureGeometry.pixelLength(1), 1)
        XCTAssertEqual(CaptureGeometry.pixelLength(1919.6), 1920)
        XCTAssertEqual(CaptureGeometry.pixelLength(1919.4), 1919)
    }

    /// The reason this helper exists at all: `Int(Double.infinity)` and `Int(Double.nan)` are
    /// *traps*, so a window reporting a degenerate frame would take the whole app down rather than
    /// produce a wrong number. Both must come back as `nil` instead.
    func testPixelLengthRejectsNonFiniteValues() {
        XCTAssertNil(CaptureGeometry.pixelLength(.infinity))
        XCTAssertNil(CaptureGeometry.pixelLength(-.infinity))
        XCTAssertNil(CaptureGeometry.pixelLength(.nan))
        XCTAssertNil(CaptureGeometry.pixelLength(.signalingNaN))
    }

    /// A negative length is not a length, and a value far past any real framebuffer is a frame that
    /// has gone wrong upstream rather than a measurement.
    func testPixelLengthRejectsNegativeAndAbsurdValues() {
        XCTAssertNil(CaptureGeometry.pixelLength(-1))
        XCTAssertNil(CaptureGeometry.pixelLength(-0.4))
        XCTAssertNil(CaptureGeometry.pixelLength(CaptureGeometry.maximumPixelLength + 1))
        XCTAssertNil(CaptureGeometry.pixelLength(1e18))
    }

    /// The bound itself is inclusive, and a real 16K framebuffer sits comfortably inside it — the
    /// guard must reject nonsense without rejecting any display that could actually exist.
    func testPixelLengthAcceptsEverythingUpToItsBound() {
        XCTAssertEqual(CaptureGeometry.pixelLength(CaptureGeometry.maximumPixelLength), 100_000)
        XCTAssertEqual(CaptureGeometry.pixelLength(15360), 15360)
    }
}
