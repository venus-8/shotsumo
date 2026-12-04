import XCTest

@testable import ShotSumo

/// `AspectRatioLock` — the pure arithmetic behind issue #263's ratio lock, asserted directly
/// rather than through the overlay. Everything the overlay does with a locked selection goes
/// through `constrainedRect(from:to:within:)`, so this file is where each preset, each drag
/// direction, each resize-handle anchor and each degenerate input are pinned down; the view's own
/// drawing and hit-testing need a window server and are exercised by hand.
final class AspectRatioLockTests: XCTestCase {

    /// A display-sized play area, at a negative-free origin like an overlay view's own bounds.
    private let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// Deliberately generous: these are point-space rectangles built from divisions like 16/9, so
    /// exact `Double` equality is the wrong assertion, but anything above a thousandth of a point
    /// is a real error and not float noise.
    private let accuracy: CGFloat = 0.0001

    private let everyPreset: [AspectRatioLock] = [.square]
        + AspectRatioLock.landscapePresets
        + AspectRatioLock.portraitPresets

    // MARK: - The ratios themselves

    /// The seven presets are the seven the menu lists, and the portrait group is exactly the
    /// landscape group inverted — issue #263's "landscape ratios in one group, their portrait
    /// inverses in the next". A transposed pair here would ship a menu whose two halves quietly
    /// disagree.
    func testPortraitPresetsAreTheLandscapeOnesInverted() {
        XCTAssertEqual(AspectRatioLock.landscapePresets.count, AspectRatioLock.portraitPresets.count)
        for (landscape, portrait) in zip(AspectRatioLock.landscapePresets, AspectRatioLock.portraitPresets) {
            XCTAssertEqual(
                portrait.widthOverHeight,
                1 / landscape.widthOverHeight,
                accuracy: accuracy,
                "\(portrait.title) must be \(landscape.title) inverted"
            )
        }
    }

    /// Every preset's title is the ratio a user reads off the menu, and every one of them is a
    /// finite, positive width ÷ height — the precondition `constrainedRect` relies on.
    func testEveryPresetHasAUsableRatioAndItsMenuTitle() {
        let expected: [(AspectRatioLock, String, CGFloat)] = [
            (.square, "1:1", 1),
            (.landscape4x3, "4:3", 4.0 / 3.0),
            (.landscape3x2, "3:2", 3.0 / 2.0),
            (.landscape16x9, "16:9", 16.0 / 9.0),
            (.portrait3x4, "3:4", 3.0 / 4.0),
            (.portrait2x3, "2:3", 2.0 / 3.0),
            (.portrait9x16, "9:16", 9.0 / 16.0),
        ]
        for (lock, title, ratio) in expected {
            XCTAssertEqual(lock.title, title)
            XCTAssertEqual(lock.badgeLabel, title, "a preset's badge label is its menu title")
            XCTAssertEqual(lock.widthOverHeight, ratio, accuracy: accuracy)
            XCTAssertTrue(lock.widthOverHeight.isFinite && lock.widthOverHeight > 0)
        }
    }

    // MARK: - `Current Ratio`

    /// "Current Ratio" freezes the ratio of a rect, not the rect — and a selection locked to its
    /// own ratio must come back unchanged, which is the only observable promise the item makes.
    func testCurrentRatioFreezesTheRatioAndIsIdempotentOnItsOwnRect() {
        let rect = CGRect(x: 120, y: 80, width: 640, height: 271)
        guard let lock = AspectRatioLock.frozen(from: rect) else {
            return XCTFail("a 640×271 selection has a ratio to freeze")
        }
        XCTAssertEqual(lock.widthOverHeight, 640.0 / 271.0, accuracy: accuracy)
        XCTAssertEqual(lock.title, "Current Ratio")
        XCTAssertEqual(lock.badgeLabel, "2.36:1", "a frozen ratio reads as its number in the badge")

        let reapplied = lock.constrainedRect(
            from: CGPoint(x: rect.minX, y: rect.minY),
            to: CGPoint(x: rect.maxX, y: rect.maxY),
            within: bounds
        )
        assertRect(reapplied, equals: rect, "re-locking a selection to its own ratio must not move it")
    }

    /// A selection with no area has no ratio to freeze: `nil` is what lets the overlay disable the
    /// menu item instead of locking every future drag to a ratio of zero or infinity.
    func testCurrentRatioRefusesADegenerateRect() {
        XCTAssertNil(AspectRatioLock.frozen(from: .zero))
        XCTAssertNil(AspectRatioLock.frozen(from: CGRect(x: 10, y: 10, width: 0, height: 200)))
        XCTAssertNil(AspectRatioLock.frozen(from: CGRect(x: 10, y: 10, width: 200, height: 0)))
        XCTAssertNil(AspectRatioLock.frozen(from: CGRect(x: 10, y: 10, width: CGFloat.infinity, height: 200)))
        XCTAssertNil(AspectRatioLock.frozen(from: CGRect(x: 10, y: 10, width: 200, height: CGFloat.nan)))
    }

    /// A frozen ratio is printed as a number, not as the word "Custom" — the badge and the menu's
    /// `Current Ratio` row both say `1.60:1`, which is the only form that answers "locked to
    /// *what*?". Two decimals, rounded, so `16:9` frozen off a real rectangle reads `1.78:1` and
    /// not `1.7778:1`.
    func testAFrozenRatioIsLabelledAsItsNumber() {
        XCTAssertEqual(AspectRatioLock.custom(widthOverHeight: 1.6).badgeLabel, "1.60:1")
        XCTAssertEqual(AspectRatioLock.custom(widthOverHeight: 1.6).numericLabel, "1.60:1")
        XCTAssertEqual(
            AspectRatioLock.custom(widthOverHeight: 16.0 / 9.0).badgeLabel,
            "1.78:1",
            "two decimals, rounded — not truncated"
        )
        XCTAssertEqual(AspectRatioLock.custom(widthOverHeight: 0.5625).badgeLabel, "0.56:1")

        // A ratio no drag could satisfy has no honest number to print. `frozen(from:)` cannot
        // produce one of these, but the case is reachable by construction and must not print
        // `nan:1` into the badge.
        for ratio: CGFloat in [0, -2, .nan, .infinity] {
            XCTAssertEqual(
                AspectRatioLock.custom(widthOverHeight: ratio).badgeLabel,
                "Custom",
                "ratio \(ratio) has no number to name"
            )
        }
    }

    // MARK: - Engaging a ratio on a selection that already exists

    /// The core of the feature the two-phase overlay makes possible: a rectangle is already on
    /// screen, a ratio is picked, and the rectangle reshapes under it. Every preset must hold its
    /// ratio, keep the **top-left** corner exactly where it was, cover the rectangle it replaced,
    /// and stay on the display.
    ///
    /// The rect is placed with room below and to the right of its top-left corner on purpose:
    /// that is the direction the reshape grows in, and the "shrink to fit" case is asserted
    /// separately below rather than confused with this one.
    func testEngagingARatioReshapesAnExistingSelectionAroundItsTopLeftCorner() {
        let existing = CGRect(x: 100, y: 500, width: 300, height: 200)
        for lock in everyPreset {
            let applied = lock.applied(to: existing, within: bounds)

            XCTAssertEqual(
                applied.width / applied.height,
                lock.widthOverHeight,
                accuracy: accuracy,
                "\(lock.title) must hold its ratio"
            )
            XCTAssertEqual(applied.minX, existing.minX, accuracy: accuracy, "\(lock.title): the left edge must not move")
            XCTAssertEqual(applied.maxY, existing.maxY, accuracy: accuracy, "\(lock.title): the top edge must not move")
            XCTAssertTrue(
                applied.insetBy(dx: -accuracy, dy: -accuracy).contains(existing),
                "\(lock.title) produced \(applied), which does not cover \(existing)"
            )
            XCTAssertTrue(bounds.contains(applied), "\(lock.title) produced \(applied), outside \(bounds)")
        }
    }

    /// A selection that already has the picked ratio must come back where it was — otherwise
    /// picking `4:3` on a 4:3 rectangle would nudge it for no reason the user could explain.
    func testEngagingARatioASelectionAlreadyHasLeavesItWhereItIs() {
        let existing = CGRect(x: 300, y: 250, width: 480, height: 270) // exactly 16:9
        assertRect(
            AspectRatioLock.landscape16x9.applied(to: existing, within: bounds),
            equals: existing,
            "a 16:9 selection locked to 16:9"
        )

        guard let frozen = AspectRatioLock.frozen(from: existing) else {
            return XCTFail("a 480×270 selection has a ratio to freeze")
        }
        assertRect(frozen.applied(to: existing, within: bounds), equals: existing, "locked to its own frozen ratio")
    }

    /// A reshape with no room left runs the same "shrink about the anchor" step the initial drag
    /// does: the ratio still holds exactly and the top-left corner still does not move — the
    /// rectangle simply ends up smaller than the one it replaced rather than hanging off the edge.
    func testAReshapeWithNoRoomShrinksAboutTheTopLeftCornerInsteadOfLeavingTheDisplay() {
        // 200 points of room to the right of the left edge, 200 below the top edge.
        let existing = CGRect(x: bounds.maxX - 240, y: 100, width: 200, height: 100)
        let applied = AspectRatioLock.portrait9x16.applied(to: existing, within: bounds)

        XCTAssertEqual(applied.minX, existing.minX, accuracy: accuracy, "the left edge must not move")
        XCTAssertEqual(applied.maxY, existing.maxY, accuracy: accuracy, "the top edge must not move")
        XCTAssertEqual(applied.height, 200, accuracy: accuracy, "capped by the room below the top edge")
        XCTAssertEqual(applied.width, 200 * 9.0 / 16.0, accuracy: accuracy, "and 9:16 caps the width with it")
        XCTAssertTrue(bounds.contains(applied), "\(applied) must stay on the display")
    }

    /// A selection with no area, or one arrived at through non-finite arithmetic, comes back
    /// untouched. There is no ratio to impose on a rectangle that is not there, and returning the
    /// input is the one answer that cannot make a pending selection worse than it was.
    func testEngagingARatioOnADegenerateSelectionReturnsItUnchanged() {
        let degenerate: [CGRect] = [
            .zero,
            CGRect(x: 10, y: 10, width: 0, height: 200),
            CGRect(x: 10, y: 10, width: 200, height: 0),
            CGRect(x: 10, y: 10, width: CGFloat.infinity, height: 200),
        ]
        for lock in everyPreset {
            for rect in degenerate {
                XCTAssertEqual(lock.applied(to: rect, within: bounds), rect, "\(lock.title) on \(rect)")
            }
        }

        // NaN cannot be compared with `==`, so it is asserted field by field: the point is that
        // nothing was computed from it, not that some particular rect came back.
        let notANumber = CGRect(x: 10, y: 10, width: 200, height: CGFloat.nan)
        let applied = AspectRatioLock.square.applied(to: notANumber, within: bounds)
        XCTAssertEqual(applied.origin.x, 10, accuracy: accuracy)
        XCTAssertEqual(applied.origin.y, 10, accuracy: accuracy)
        XCTAssertEqual(applied.size.width, 200, accuracy: accuracy)
        XCTAssertTrue(applied.size.height.isNaN, "the input's own NaN height must come straight back")
    }

    // MARK: - The constraint, per preset

    /// Every preset holds its ratio exactly, for a drag with plenty of room in both axes. This is
    /// the whole feature in one assertion: whatever the pointer does, width ÷ height comes back as
    /// the ratio that was asked for.
    func testEveryPresetHoldsItsRatioOnAnOrdinaryDrag() {
        let anchor = CGPoint(x: 200, y: 200)
        let moving = CGPoint(x: 500, y: 420)
        for lock in everyPreset {
            let rect = lock.constrainedRect(from: anchor, to: moving, within: bounds)
            XCTAssertEqual(
                rect.width / rect.height,
                lock.widthOverHeight,
                accuracy: accuracy,
                "\(lock.title) must hold its ratio"
            )
        }
    }

    /// The rect grows to *enclose* the drag rather than shrinking to fit inside it — the same
    /// outward-rounding promise `CaptureGeometry.integralPixelRect` makes about the pixel crop.
    /// Shrinking instead would drop part of what the pointer swept over, silently.
    func testTheConstrainedRectEnclosesTheDragItWasBuiltFrom() {
        let anchor = CGPoint(x: 100, y: 100)
        let moving = CGPoint(x: 500, y: 200) // wide and short: a 1:1 lock must grow the height
        let free = CGRect(x: 100, y: 100, width: 400, height: 100)

        let square = AspectRatioLock.square.constrainedRect(from: anchor, to: moving, within: bounds)
        assertRect(square, equals: CGRect(x: 100, y: 100, width: 400, height: 400))
        XCTAssertTrue(square.contains(free), "the locked rect must contain the free one it came from")

        // The mirror case: tall and narrow under the same 1:1 lock grows the width instead.
        let tall = AspectRatioLock.square.constrainedRect(
            from: anchor,
            to: CGPoint(x: 160, y: 500),
            within: bounds
        )
        assertRect(tall, equals: CGRect(x: 100, y: 100, width: 400, height: 400))
    }

    /// 16:9 and its inverse on the same drag: the landscape lock is as wide as the drag and taller
    /// only as far as the ratio demands, the portrait lock the other way round. Hand-computed so a
    /// sign or a reciprocal slipping through would fail rather than merely look plausible.
    func testLandscapeAndPortraitLocksResolveTheSameDragDifferently() {
        let anchor = CGPoint(x: 0, y: 0)
        let moving = CGPoint(x: 320, y: 320)

        let landscape = AspectRatioLock.landscape16x9.constrainedRect(from: anchor, to: moving, within: bounds)
        // The vertical travel is what dominates here: 320 tall at 16:9 is 568.9 wide.
        assertRect(landscape, equals: CGRect(x: 0, y: 0, width: 320 * 16.0 / 9.0, height: 320))

        let portrait = AspectRatioLock.portrait9x16.constrainedRect(from: anchor, to: moving, within: bounds)
        assertRect(portrait, equals: CGRect(x: 0, y: 0, width: 320, height: 320 * 16.0 / 9.0))
    }

    // MARK: - Drag direction

    /// All four drag directions out of one anchor produce the same size, mirrored about the
    /// anchor — dragging up-left is as valid as down-right (`CaptureGeometry.rect(from:to:)` says
    /// the same about a free selection) and the anchor corner must not move in any of them.
    func testAllFourDragDirectionsMirrorAroundTheAnchor() {
        let anchor = CGPoint(x: 700, y: 450)
        let travel = CGSize(width: 300, height: 180)
        let lock = AspectRatioLock.landscape3x2 // 300×200 encloses 300×180

        let directions: [(dx: CGFloat, dy: CGFloat)] = [(1, 1), (-1, 1), (1, -1), (-1, -1)]
        for (dx, dy) in directions {
            let moving = CGPoint(x: anchor.x + travel.width * dx, y: anchor.y + travel.height * dy)
            let rect = lock.constrainedRect(from: anchor, to: moving, within: bounds)

            XCTAssertEqual(rect.width, 300, accuracy: accuracy, "direction (\(dx), \(dy))")
            XCTAssertEqual(rect.height, 200, accuracy: accuracy, "direction (\(dx), \(dy))")

            let anchoredX = dx > 0 ? rect.minX : rect.maxX
            let anchoredY = dy > 0 ? rect.minY : rect.maxY
            XCTAssertEqual(anchoredX, anchor.x, accuracy: accuracy, "the anchor's x must not move")
            XCTAssertEqual(anchoredY, anchor.y, accuracy: accuracy, "the anchor's y must not move")
        }
    }

    // MARK: - Resize handles

    /// A resize handle is the same arithmetic with a different fixed corner: dragging any of the
    /// four corners of an existing selection, with the *opposite* corner passed as the anchor,
    /// must leave that opposite corner exactly where it was and still hold the ratio. This is what
    /// "the lock survives the resize handles, not only the initial drag" means in arithmetic.
    func testEachResizeHandleKeepsItsOppositeCornerFixed() {
        let existing = CGRect(x: 300, y: 250, width: 480, height: 270) // already 16:9
        let lock = AspectRatioLock.landscape16x9

        let corners: [(name: String, handle: CGPoint, anchor: CGPoint)] = [
            ("bottom-left",  CGPoint(x: existing.minX, y: existing.minY), CGPoint(x: existing.maxX, y: existing.maxY)),
            ("bottom-right", CGPoint(x: existing.maxX, y: existing.minY), CGPoint(x: existing.minX, y: existing.maxY)),
            ("top-left",     CGPoint(x: existing.minX, y: existing.maxY), CGPoint(x: existing.maxX, y: existing.minY)),
            ("top-right",    CGPoint(x: existing.maxX, y: existing.maxY), CGPoint(x: existing.minX, y: existing.minY)),
        ]

        for corner in corners {
            // Pull the handle 90 points further out along both axes, away from its anchor.
            let outward = CGPoint(
                x: corner.handle.x + (corner.handle.x < corner.anchor.x ? -90 : 90),
                y: corner.handle.y + (corner.handle.y < corner.anchor.y ? -90 : 90)
            )
            let resized = lock.constrainedRect(from: corner.anchor, to: outward, within: bounds)

            XCTAssertEqual(
                resized.width / resized.height,
                lock.widthOverHeight,
                accuracy: accuracy,
                "\(corner.name) handle must hold the ratio"
            )
            XCTAssertTrue(
                cornerIsPresent(corner.anchor, in: resized),
                "\(corner.name) handle must leave its opposite corner at \(corner.anchor), got \(resized)"
            )
            XCTAssertGreaterThan(resized.width, existing.width, "\(corner.name) handle dragged outward must grow")
        }
    }

    /// Dragging a handle *inward*, past the anchor, flips the selection through it rather than
    /// collapsing — the same behaviour a free selection already has, kept under the lock.
    func testAHandleDraggedPastItsAnchorFlipsTheSelection() {
        let anchor = CGPoint(x: 400, y: 400)
        let lock = AspectRatioLock.square
        let flipped = lock.constrainedRect(from: anchor, to: CGPoint(x: 250, y: 250), within: bounds)
        assertRect(flipped, equals: CGRect(x: 250, y: 250, width: 150, height: 150))
    }

    // MARK: - Staying on the display

    /// A locked drag that runs off the edge shrinks about its anchor with the ratio intact,
    /// instead of clamping the pointer and bending the ratio. The whole point of the lock is that
    /// the number never lies, including at the edge of the screen.
    func testALockedDragIsScaledDownToFitTheDisplayWithoutBendingTheRatio() {
        // Anchored 200 points from the right edge, dragged far past it.
        let anchor = CGPoint(x: bounds.maxX - 200, y: 100)
        let rect = AspectRatioLock.square.constrainedRect(
            from: anchor,
            to: CGPoint(x: bounds.maxX + 500, y: 800),
            within: bounds
        )
        XCTAssertEqual(rect.width, 200, accuracy: accuracy, "width is capped by the room to the right")
        XCTAssertEqual(rect.height, 200, accuracy: accuracy, "and 1:1 caps the height with it")
        XCTAssertTrue(bounds.contains(rect), "\(rect) must stay on the display")
    }

    /// The vertical edge behaves the same way, and a 16:9 lock capped by height comes back
    /// exactly 16/9 as wide — the case where clamping the pointer instead would have produced a
    /// rect that is neither the drag nor the ratio.
    func testTheVerticalEdgeCapsTheRatioTheSameWay() {
        let anchor = CGPoint(x: 100, y: bounds.maxY - 180)
        let rect = AspectRatioLock.landscape16x9.constrainedRect(
            from: anchor,
            to: CGPoint(x: 1300, y: bounds.maxY + 400),
            within: bounds
        )
        XCTAssertEqual(rect.height, 180, accuracy: accuracy)
        XCTAssertEqual(rect.width, 180 * 16.0 / 9.0, accuracy: accuracy)
        XCTAssertTrue(bounds.contains(rect))
    }

    /// Every preset, dragged from a corner all the way to the far corner, still fits — a lock
    /// whose ratio disagrees with the display's would otherwise hang off one edge or the other.
    func testNoPresetCanBeDraggedOffTheDisplay() {
        for lock in everyPreset {
            let rect = lock.constrainedRect(
                from: CGPoint(x: bounds.minX, y: bounds.minY),
                to: CGPoint(x: bounds.maxX * 3, y: bounds.maxY * 3),
                within: bounds
            )
            XCTAssertTrue(bounds.contains(rect), "\(lock.title) produced \(rect), outside \(bounds)")
            XCTAssertEqual(rect.width / rect.height, lock.widthOverHeight, accuracy: accuracy, lock.title)
        }
    }

    // MARK: - Degenerate input

    /// A drag that has not moved yet is empty at the anchor, for every preset. "Too small to be a
    /// selection" is `SelectionOverlayView.minimumDragDistance`'s call, not this type's, so the
    /// answer here is an honest zero rather than an invented minimum.
    func testAZeroLengthDragIsEmptyAtTheAnchor() {
        let anchor = CGPoint(x: 512, y: 384)
        for lock in everyPreset {
            let rect = lock.constrainedRect(from: anchor, to: anchor, within: bounds)
            XCTAssertEqual(rect.origin, anchor, "\(lock.title)")
            XCTAssertEqual(rect.width, 0, accuracy: accuracy, "\(lock.title)")
            XCTAssertEqual(rect.height, 0, accuracy: accuracy, "\(lock.title)")
        }
    }

    /// A drag along one axis only still produces a rect with the locked ratio — a zero-width or
    /// zero-height *proposal* is a normal moment in every drag (the first pixel of travel), not an
    /// error, and it must not divide by zero or collapse the other axis.
    func testASingleAxisDragStillProducesTheLockedRatio() {
        let anchor = CGPoint(x: 200, y: 200)
        for lock in everyPreset {
            let horizontal = lock.constrainedRect(from: anchor, to: CGPoint(x: 500, y: 200), within: bounds)
            XCTAssertEqual(horizontal.width, 300, accuracy: accuracy, "\(lock.title) horizontal")
            XCTAssertEqual(horizontal.height, 300 / lock.widthOverHeight, accuracy: accuracy, "\(lock.title) horizontal")

            let vertical = lock.constrainedRect(from: anchor, to: CGPoint(x: 200, y: 500), within: bounds)
            XCTAssertEqual(vertical.height, 300, accuracy: accuracy, "\(lock.title) vertical")
            XCTAssertEqual(vertical.width, 300 * lock.widthOverHeight, accuracy: accuracy, "\(lock.title) vertical")
        }
    }

    /// A `.custom` built by hand out of a ratio no drag could satisfy falls back to a free
    /// selection rather than returning something undefined. `frozen(from:)` cannot produce one of
    /// these, but the case is reachable by construction and must not divide by zero.
    func testAnUnusableCustomRatioFallsBackToAFreeSelection() {
        let anchor = CGPoint(x: 100, y: 100)
        let moving = CGPoint(x: 400, y: 220)
        for ratio: CGFloat in [0, -2, .nan, .infinity] {
            let rect = AspectRatioLock.custom(widthOverHeight: ratio)
                .constrainedRect(from: anchor, to: moving, within: bounds)
            assertRect(rect, equals: CGRect(x: 100, y: 100, width: 300, height: 120), "ratio \(ratio)")
        }
    }

    /// An empty `bounds` — a display the overlay never got a real frame for — must not scale the
    /// selection to nothing. The fit step is skipped and the ratio still holds.
    func testAnEmptyBoundsSkipsTheFitRatherThanCollapsingTheSelection() {
        let rect = AspectRatioLock.landscape4x3.constrainedRect(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 400, y: 400),
            within: .zero
        )
        XCTAssertEqual(rect.width / rect.height, 4.0 / 3.0, accuracy: accuracy)
        XCTAssertGreaterThan(rect.width, 0)
    }

    // MARK: - The session store

    /// The store is a plain in-memory box (issue #263's "session-only, not `SettingsStore`"), and
    /// picking the active ratio again is what turns the lock off — the menu has no "None" row.
    @MainActor
    func testTheStoreTogglesTheActiveRatioOff() {
        let store = AspectRatioLockStore()
        XCTAssertNil(store.lock, "a fresh session starts free")

        store.toggle(.landscape16x9)
        XCTAssertEqual(store.lock, .landscape16x9)

        store.toggle(.square)
        XCTAssertEqual(store.lock, .square, "a different ratio replaces the active one")

        store.toggle(.square)
        XCTAssertNil(store.lock, "the active ratio picked again clears the lock")

        store.set(nil)
        XCTAssertNil(store.lock)
    }

    // MARK: - Helpers

    private func assertRect(
        _ actual: CGRect,
        equals expected: CGRect,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: accuracy, "minX \(message)", file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: accuracy, "minY \(message)", file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: accuracy, "width \(message)", file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: accuracy, "height \(message)", file: file, line: line)
    }

    /// Whether `corner` is one of `rect`'s four corners, within `accuracy`.
    private func cornerIsPresent(_ corner: CGPoint, in rect: CGRect) -> Bool {
        let xs = [rect.minX, rect.maxX]
        let ys = [rect.minY, rect.maxY]
        return xs.contains { abs($0 - corner.x) <= accuracy } && ys.contains { abs($0 - corner.y) <= accuracy }
    }
}
