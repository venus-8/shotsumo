import AppKit
import CoreGraphics
import XCTest

@testable import ShotSumo

/// The remembered-region feature behind "Capture Same Region Again" (issue #199).
///
/// Two halves are worth asserting here, and both are pure enough to run headlessly even though
/// this suite is hosted inside a real ShotSumo process:
///
///  * **`LastRegionStore`** — what it holds, when it reports itself unavailable, and that it
///    announces a change. The availability rule is the part that regresses invisibly: get it wrong
///    in the permissive direction and the menu item stays enabled after a display is unplugged,
///    then a click captures nothing.
///  * **The rect → pixel-crop derivation.** Nothing pixel-sized is cached (see `LastRegion`), so a
///    repeat re-derives its crop from whatever display mode is current. That derivation is
///    `CaptureGeometry`'s, exercised here at two scale factors and against a clamped rect, because
///    a scale mistake is exactly the kind of bug that looks right at the origin and drifts across
///    the frame.
///
/// What is deliberately **not** here: driving an actual capture. `.repeatRegion` freezes a real
/// display through ScreenCaptureKit, which needs the Screen Recording grant and puts a picture of
/// the tester's screen into the assertion — the same reason the whole capture pipeline is out of
/// reach for both suites. A human checks the live capture path by hand instead.
/// Reference box for `testOnlyARealChangeIsAnnounced`: a `NotificationCenter` observer block is
/// `@Sendable`, so it cannot capture a mutable local. `@unchecked` is safe here because
/// `LastRegionStore` posts synchronously from its own main-actor methods, so every read and write
/// below happens on the main actor in a defined order.
private final class PostCounter: @unchecked Sendable {
    var value = 0
}

@MainActor
final class LastRegionTests: XCTestCase {

    // MARK: - Store lifecycle

    func testAFreshStoreHasNothingToRepeat() {
        let store = LastRegionStore()
        XCTAssertNil(store.region)
        XCTAssertNil(store.usableRegion)
        XCTAssertFalse(store.canRepeat, "The menu item must be disabled before any region capture")
    }

    func testRecordingAReallyAttachedDisplayMakesARepeatAvailable() throws {
        let screens = ScreenGeometry.current()
        let screen = try XCTUnwrap(screens.first, "This test needs at least one attached display")

        let store = LastRegionStore()
        store.record(LastRegion(displayID: screen.displayID, selectionInScreenPoints: CGRect(x: 4, y: 4, width: 40, height: 30)))

        XCTAssertTrue(store.canRepeat)
        XCTAssertEqual(store.usableRegion?.displayID, screen.displayID)
    }

    func testRecordingReplacesTheEarlierRegion() {
        let store = LastRegionStore()
        store.record(LastRegion(displayID: 7, selectionInScreenPoints: CGRect(x: 0, y: 0, width: 10, height: 10)))
        store.record(LastRegion(displayID: 9, selectionInScreenPoints: CGRect(x: 1, y: 2, width: 3, height: 4)))

        XCTAssertEqual(store.region, LastRegion(displayID: 9, selectionInScreenPoints: CGRect(x: 1, y: 2, width: 3, height: 4)))
    }

    func testClearingForgetsTheRegion() {
        let store = LastRegionStore()
        store.record(LastRegion(displayID: 7, selectionInScreenPoints: CGRect(x: 0, y: 0, width: 10, height: 10)))
        store.clear()

        XCTAssertNil(store.region)
        XCTAssertFalse(store.canRepeat)
    }

    /// The status-bar menu evaluates its content body once per session (verified — see
    /// `MenuContent`), so the notification is the only thing that can ever re-enable the item.
    /// An identical re-record posts nothing, so nothing churns when the same rectangle is shot
    /// repeatedly.
    func testOnlyARealChangeIsAnnounced() {
        let store = LastRegionStore()
        let posts = PostCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: LastRegionStore.didChangeNotification,
            object: store,
            queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        let region = LastRegion(displayID: 7, selectionInScreenPoints: CGRect(x: 0, y: 0, width: 10, height: 10))
        store.record(region)
        XCTAssertEqual(posts.value, 1, "Recording the first region must announce itself")

        store.record(region)
        XCTAssertEqual(posts.value, 1, "Re-recording the same rectangle is not a change")

        store.clear()
        XCTAssertEqual(posts.value, 2, "Clearing must announce itself so the item greys out again")

        store.clear()
        XCTAssertEqual(posts.value, 2, "Clearing an already-empty store is not a change")
    }

    // MARK: - Availability

    private func geometry(id: CGDirectDisplayID, points: CGRect, scale: CGFloat) -> ScreenGeometry {
        ScreenGeometry(
            displayID: id,
            frame: points,
            pixelSize: CGSize(width: points.width * scale, height: points.height * scale)
        )
    }

    func testARegionOnADisplayThatIsGoneIsUnavailable() {
        let region = LastRegion(displayID: 42, selectionInScreenPoints: CGRect(x: 10, y: 10, width: 100, height: 80))

        XCTAssertFalse(region.isUsable(on: []), "No displays at all means nothing to re-capture")
        XCTAssertFalse(
            region.isUsable(on: [geometry(id: 1, points: CGRect(x: 0, y: 0, width: 1470, height: 956), scale: 2)]),
            "A different display is not a substitute — the remembered one is gone"
        )
    }

    func testARegionStillOnItsDisplayIsAvailable() {
        let screens = [geometry(id: 1, points: CGRect(x: 0, y: 0, width: 1470, height: 956), scale: 2)]
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 10, y: 10, width: 100, height: 80))

        XCTAssertTrue(region.isUsable(on: screens))
    }

    /// A display placed left of and below the menu-bar one has a negative `NSScreen.frame` origin,
    /// but the remembered selection is in that display's **own** local points — so availability is
    /// decided against its size, not its position. Getting this wrong would disable the feature on
    /// every secondary display.
    func testAvailabilityIgnoresWhereTheDisplaySits() {
        let screens = [geometry(id: 2, points: CGRect(x: -560, y: -1440, width: 2560, height: 1440), scale: 1)]
        let region = LastRegion(displayID: 2, selectionInScreenPoints: CGRect(x: 2400, y: 1300, width: 100, height: 100))

        XCTAssertTrue(region.isUsable(on: screens))
    }

    // MARK: - Clamping

    func testAnOverhangingRegionIsClampedRatherThanRefused() throws {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 900, y: 700, width: 200, height: 200))
        let clamped = try XCTUnwrap(
            region.clampedSelection(toScreenSize: CGSize(width: 1000, height: 800)),
            "A rect that merely overhangs a smaller display must still capture the part that exists"
        )

        XCTAssertEqual(clamped, CGRect(x: 900, y: 700, width: 100, height: 100))
        XCTAssertTrue(region.isUsable(on: [geometry(id: 1, points: CGRect(x: 0, y: 0, width: 1000, height: 800), scale: 2)]))
    }

    func testARegionEntirelyOffTheDisplayIsUnavailable() {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 2000, y: 1500, width: 300, height: 200))

        XCTAssertNil(region.clampedSelection(toScreenSize: CGSize(width: 1000, height: 800)))
        XCTAssertFalse(region.isUsable(on: [geometry(id: 1, points: CGRect(x: 0, y: 0, width: 1000, height: 800), scale: 2)]))
    }

    /// A sliver under a point wide survives the intersection but cannot produce a crop, so it is
    /// refused up front rather than failing later with an empty-crop error.
    func testASubPointSliverIsUnavailable() {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 999.5, y: 100, width: 50, height: 50))

        XCTAssertNil(region.clampedSelection(toScreenSize: CGSize(width: 1000, height: 800)))
    }

    func testAZeroSizedDisplayIsUnavailable() {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 0, y: 0, width: 10, height: 10))

        XCTAssertNil(region.clampedSelection(toScreenSize: .zero))
    }

    // MARK: - Pixel-crop derivation

    /// A repeat re-derives the crop from the display mode that is current when it runs, which is
    /// the whole reason no pixel rect is cached. Same remembered rectangle, two scale factors, two
    /// different crops — and the y term flips, because screen-local points grow up while image
    /// pixels grow down.
    func testTheSameRegionDerivesDifferentCropsAtDifferentScales() throws {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 10, y: 10, width: 20, height: 15))
        let framePoints = CGRect(x: 0, y: 0, width: 100, height: 50)

        let atOneX = try frozen(framePoints: framePoints, scale: 1)
        let cropAtOneX = try XCTUnwrap(
            CaptureGeometry.cropRect(forSelectionInScreenPoints: region.selectionInScreenPoints, on: atOneX)
        )
        XCTAssertEqual(atOneX.scale, 1)
        XCTAssertEqual(cropAtOneX, CGRect(x: 10, y: 25, width: 20, height: 15))

        let atTwoX = try frozen(framePoints: framePoints, scale: 2)
        let cropAtTwoX = try XCTUnwrap(
            CaptureGeometry.cropRect(forSelectionInScreenPoints: region.selectionInScreenPoints, on: atTwoX)
        )
        XCTAssertEqual(atTwoX.scale, 2)
        XCTAssertEqual(cropAtTwoX, CGRect(x: 20, y: 50, width: 40, height: 30))
    }

    /// The clamp and the derivation together: the part of an overhanging region that still exists
    /// is what gets cropped, at the current scale, and it lands inside the image.
    func testAClampedRegionCropsToThePartThatStillExists() throws {
        let region = LastRegion(displayID: 1, selectionInScreenPoints: CGRect(x: 80, y: 40, width: 40, height: 30))
        let screen = try frozen(framePoints: CGRect(x: 0, y: 0, width: 100, height: 50), scale: 2)

        let clamped = try XCTUnwrap(region.clampedSelection(toScreenSize: screen.frame.size))
        XCTAssertEqual(clamped, CGRect(x: 80, y: 40, width: 20, height: 10))

        let crop = try XCTUnwrap(CaptureGeometry.cropRect(forSelectionInScreenPoints: clamped, on: screen))
        XCTAssertEqual(crop, CGRect(x: 160, y: 0, width: 40, height: 20))
        XCTAssertNotNil(screen.image.cropping(to: crop), "The derived crop must be inside the frozen frame")
    }

    /// `FrozenScreen` measures its scale from the image it was actually handed, so the fixture
    /// image is sized from `scale` rather than the geometry's `pixelSize` — the same discipline the
    /// real pipeline uses when the `screencapture` fallback delivers an unexpected size.
    private func frozen(framePoints: CGRect, scale: CGFloat) throws -> FrozenScreen {
        FrozenScreen(
            geometry: geometry(id: 1, points: framePoints, scale: scale),
            image: try makeFixtureImage(
                width: Int(framePoints.width * scale),
                height: Int(framePoints.height * scale)
            )
        )
    }
}
