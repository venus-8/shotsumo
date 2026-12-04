import XCTest

@testable import ShotSumo

/// `SelectionAdjustment` — the arithmetic behind issue #322's two-phase region selection, asserted
/// directly rather than through the overlay. Once the marquee is released the rectangle stays on
/// screen with eight handles on it, and every one of the questions that raises — which handle a
/// press grabs, where an edge goes when it is dragged, what happens when it is dragged past its
/// anchor, how a ratio lock survives a side handle, how far a move may slide — is answered here.
///
/// What this file does **not** cover: anything that needs a window server. The overlay's drawing,
/// its cursor rects, the Return/Esc keys that commit and cancel, and the live feel of a drag are
/// exercised by hand. The split is the same one `AspectRatioLockTests` makes, for the same
/// reason — that type is also reused here, so its own file still owns the ratio arithmetic and
/// this one only asserts that each handle hands it the right anchor.
final class SelectionAdjustmentTests: XCTestCase {

    /// A display-sized play area, at a negative-free origin like an overlay view's own bounds.
    /// Unflipped: `minY` is the bottom of the display, so `.top` handles live at `maxY`.
    private let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// A committed selection sitting comfortably inside `bounds`, already 16:9.
    private let selection = CGRect(x: 300, y: 250, width: 480, height: 270)
    /// Point-space rectangles built from divisions like 16/9 — exact `Double` equality is the wrong
    /// assertion, anything above a thousandth of a point is a real error and not float noise.
    private let accuracy: CGFloat = 0.0001

    private let everyPreset: [AspectRatioLock] = [.square]
        + AspectRatioLock.landscapePresets
        + AspectRatioLock.portraitPresets

    // MARK: - Handle geometry

    /// Each handle sits where its name says, in the overlay's **unflipped** space: `.top` is
    /// `maxY`, `.bottom` is `minY`. A flipped pair here would draw eight grips that all look right
    /// on a static screenshot and resize the wrong way the moment one is dragged.
    func testEveryHandleSitsWhereItsNameSaysInUnflippedSpace() {
        let expected: [(SelectionHandle, CGPoint)] = [
            (.bottomLeft, CGPoint(x: 300, y: 250)),
            (.bottom, CGPoint(x: 540, y: 250)),
            (.bottomRight, CGPoint(x: 780, y: 250)),
            (.left, CGPoint(x: 300, y: 385)),
            (.right, CGPoint(x: 780, y: 385)),
            (.topLeft, CGPoint(x: 300, y: 520)),
            (.top, CGPoint(x: 540, y: 520)),
            (.topRight, CGPoint(x: 780, y: 520)),
        ]
        for (handle, centre) in expected {
            XCTAssertEqual(handle.center(in: selection).x, centre.x, accuracy: accuracy, "\(handle) x")
            XCTAssertEqual(handle.center(in: selection).y, centre.y, accuracy: accuracy, "\(handle) y")
        }
        XCTAssertEqual(SelectionHandle.allCases.count, 8)
        XCTAssertEqual(SelectionHandle.corners.count, 4)
        XCTAssertEqual(SelectionHandle.edges.count, 4)
        XCTAssertTrue(SelectionHandle.corners.allSatisfy(\.isCorner))
        XCTAssertTrue(SelectionHandle.edges.allSatisfy { !$0.isCorner })
    }

    /// Every handle's anchor is the point directly opposite it: the opposite corner for a corner,
    /// the opposite edge's midpoint for an edge. This is the promise the whole resize path rests
    /// on — `AspectRatioLock.constrainedRect` is handed exactly this point — so it is asserted for
    /// all eight at once rather than trusted per call site.
    func testEveryHandleAnchorsToThePointOppositeIt() {
        for handle in SelectionHandle.allCases {
            guard let opposite = SelectionHandle(
                horizontal: handle.horizontal?.opposite,
                vertical: handle.vertical?.opposite
            ) else {
                return XCTFail("\(handle) has no opposite handle")
            }
            let anchor = handle.anchor(in: selection)
            let centre = opposite.center(in: selection)
            XCTAssertEqual(anchor.x, centre.x, accuracy: accuracy, "\(handle) anchor x")
            XCTAssertEqual(anchor.y, centre.y, accuracy: accuracy, "\(handle) anchor y")
        }
    }

    /// A corner's anchor is spelled out once, by hand, so the generic test above cannot be right
    /// for the wrong reason (both sides sharing one bug).
    func testACornerAnchorsToTheOppositeCornerByName() {
        let anchor = SelectionHandle.topRight.anchor(in: selection)
        XCTAssertEqual(anchor.x, selection.minX, accuracy: accuracy)
        XCTAssertEqual(anchor.y, selection.minY, accuracy: accuracy)

        let edgeAnchor = SelectionHandle.left.anchor(in: selection)
        XCTAssertEqual(edgeAnchor.x, selection.maxX, accuracy: accuracy, "the left handle holds the right edge fixed")
        XCTAssertEqual(edgeAnchor.y, selection.midY, accuracy: accuracy, "and centres on that edge's midpoint")
    }

    /// A handle round-trips through the two sides it drives — the mechanism a flip uses to re-name
    /// the grip under the pointer — and the one combination that names no handle is rejected
    /// rather than silently answered with an arbitrary one.
    func testAHandleIsRebuiltFromTheTwoSidesItDrives() {
        for handle in SelectionHandle.allCases {
            XCTAssertEqual(SelectionHandle(horizontal: handle.horizontal, vertical: handle.vertical), handle)
        }
        XCTAssertNil(SelectionHandle(horizontal: nil, vertical: nil), "no handle drives neither axis")
    }

    // MARK: - Hit-testing

    /// Each edge handle answers a press on the middle of its own edge, from either side of the
    /// border — the hit area is a band across the edge, not a line on it.
    func testEachEdgeAnswersAPressOnTheMiddleOfItsOwnEdge() {
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 540, y: 515), of: selection, tolerance: 10), .top)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 540, y: 528), of: selection, tolerance: 10), .top)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 540, y: 245), of: selection, tolerance: 10), .bottom)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 296, y: 385), of: selection, tolerance: 10), .left)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 784, y: 385), of: selection, tolerance: 10), .right)
    }

    /// Where a corner's target and an edge's overlap, the corner wins. A press ten points along the
    /// top edge is on that edge's line, and it still resizes both axes: someone aiming at a corner
    /// and landing slightly off must not silently get a one-axis resize.
    func testACornerWinsWhereItsTargetOverlapsAnEdges() {
        // Dead on the top edge's line, but inside the top-left corner's square.
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 306, y: 520), of: selection, tolerance: 10), .topLeft)
        // Dead on the left edge's line, inside the bottom-left corner's square.
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 300, y: 256), of: selection, tolerance: 10), .bottomLeft)
        // One point past the corner zone, the edge takes over again.
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 311, y: 520), of: selection, tolerance: 10), .top)
    }

    /// The hit area reaches `tolerance` **outside** the rect on every side. Aiming at a corner
    /// routinely lands a few points beyond it, and a target that stopped at the border would read
    /// as a broken handle rather than as a missed press.
    func testTheHitAreaReachesOutsideTheRect() {
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 290, y: 240), of: selection, tolerance: 10), .bottomLeft)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 790, y: 530), of: selection, tolerance: 10), .topRight)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 790, y: 240), of: selection, tolerance: 10), .bottomRight)
        XCTAssertEqual(SelectionAdjustment.handle(at: CGPoint(x: 290, y: 530), of: selection, tolerance: 10), .topLeft)
    }

    /// A press nowhere near the selection grabs nothing, and a non-finite one is refused rather
    /// than compared into an arbitrary answer.
    func testAPressAwayFromTheSelectionGrabsNothing() {
        XCTAssertNil(SelectionAdjustment.handle(at: CGPoint(x: 200, y: 200), of: selection, tolerance: 10))
        XCTAssertNil(SelectionAdjustment.handle(at: CGPoint(x: 540, y: 385), of: selection, tolerance: 10), "the middle is not a handle")
        XCTAssertNil(SelectionAdjustment.handle(at: CGPoint(x: CGFloat.nan, y: 385), of: selection, tolerance: 10))
    }

    /// A rectangle smaller than the handle furniture keeps only its corners — the edges have
    /// nothing left between the corner zones — and the four corners still answer four different
    /// diagonals rather than collapsing into one. A selection this small is exactly the one a user
    /// most needs to enlarge, so the handles have to keep working at it.
    func testATinyRectOffersOnlyItsCornersAndStillTellsThemApart() {
        let tiny = CGRect(x: 100, y: 100, width: 6, height: 6)
        let probes: [(CGPoint, SelectionHandle)] = [
            (CGPoint(x: 97, y: 97), .bottomLeft),
            (CGPoint(x: 109, y: 97), .bottomRight),
            (CGPoint(x: 97, y: 109), .topLeft),
            (CGPoint(x: 109, y: 109), .topRight),
        ]
        for (point, expected) in probes {
            XCTAssertEqual(SelectionAdjustment.handle(at: point, of: tiny, tolerance: 10), expected, "\(point)")
        }

        // Sweep the whole neighbourhood: nothing anywhere near it may resolve to an edge handle.
        for x in stride(from: CGFloat(88), through: 118, by: 1) {
            for y in stride(from: CGFloat(88), through: 118, by: 1) {
                if let handle = SelectionAdjustment.handle(at: CGPoint(x: x, y: y), of: tiny, tolerance: 10) {
                    XCTAssertTrue(handle.isCorner, "(\(x), \(y)) resolved to \(handle)")
                }
            }
        }
    }

    /// The three things a press can mean. "Outside" is its own answer and not a `nil` handle: the
    /// overlay starts a fresh marquee there, which is the only way to redraw a selection that
    /// landed in the wrong place without cancelling the capture.
    func testAPressIsClassifiedAsAHandleAMoveOrANewSelection() {
        XCTAssertEqual(SelectionAdjustment.grab(at: CGPoint(x: 302, y: 252), of: selection, tolerance: 10), .handle(.bottomLeft))
        XCTAssertEqual(SelectionAdjustment.grab(at: CGPoint(x: 540, y: 385), of: selection, tolerance: 10), .interior)
        XCTAssertEqual(SelectionAdjustment.grab(at: CGPoint(x: 100, y: 100), of: selection, tolerance: 10), .outside)
        // Just outside the border is still a handle, not the start of a new selection.
        XCTAssertEqual(SelectionAdjustment.grab(at: CGPoint(x: 540, y: 526), of: selection, tolerance: 10), .handle(.top))
    }

    // MARK: - Free resize

    /// Each corner moves its own two edges to the pointer and leaves the opposite corner exactly
    /// where it was.
    func testEachCornerResizesToThePointerAndLeavesItsAnchorFixed() {
        let cases: [(SelectionHandle, CGPoint, CGRect)] = [
            (.topRight, CGPoint(x: 900, y: 700), CGRect(x: 300, y: 250, width: 600, height: 450)),
            (.topLeft, CGPoint(x: 100, y: 700), CGRect(x: 100, y: 250, width: 680, height: 450)),
            (.bottomRight, CGPoint(x: 900, y: 100), CGRect(x: 300, y: 100, width: 600, height: 420)),
            (.bottomLeft, CGPoint(x: 100, y: 100), CGRect(x: 100, y: 100, width: 680, height: 420)),
        ]
        for (handle, point, expected) in cases {
            let result = SelectionAdjustment.resized(selection, handle: handle, to: point, within: bounds, lock: nil)
            assertRect(result.rect, equals: expected, "\(handle)")
            XCTAssertEqual(result.handle, handle, "no flip here, the grip does not change")

            let anchor = handle.anchor(in: selection)
            XCTAssertTrue(cornerIsPresent(anchor, in: result.rect), "\(handle) must leave \(anchor) fixed")
        }
    }

    /// An edge handle moves **only its own edge**. The other two edges come back on exactly the
    /// coordinates they had — the rule the eight-grip affordance rests on, and the one a naive
    /// "rect from anchor to pointer" implementation silently breaks by dragging the perpendicular
    /// edges along with the pointer.
    func testAnEdgeHandleLeavesThePerpendicularEdgesExactlyWhereTheyWere() {
        let cases: [(SelectionHandle, CGPoint, CGRect)] = [
            (.top, CGPoint(x: 900, y: 700), CGRect(x: 300, y: 250, width: 480, height: 450)),
            (.bottom, CGPoint(x: 900, y: 100), CGRect(x: 300, y: 100, width: 480, height: 420)),
            (.left, CGPoint(x: 100, y: 700), CGRect(x: 100, y: 250, width: 680, height: 270)),
            (.right, CGPoint(x: 900, y: 100), CGRect(x: 300, y: 250, width: 600, height: 270)),
        ]
        for (handle, point, expected) in cases {
            let result = SelectionAdjustment.resized(selection, handle: handle, to: point, within: bounds, lock: nil)
            assertRect(result.rect, equals: expected, "\(handle)")
            XCTAssertEqual(result.handle, handle)

            if handle.vertical != nil {
                XCTAssertEqual(result.rect.minX, selection.minX, accuracy: accuracy, "\(handle) must not move minX")
                XCTAssertEqual(result.rect.maxX, selection.maxX, accuracy: accuracy, "\(handle) must not move maxX")
            } else {
                XCTAssertEqual(result.rect.minY, selection.minY, accuracy: accuracy, "\(handle) must not move minY")
                XCTAssertEqual(result.rect.maxY, selection.maxY, accuracy: accuracy, "\(handle) must not move maxY")
            }
        }
    }

    /// A drag that runs off the display stops at it, on every border — the selection is confined
    /// to the display it was drawn on, the same promise the initial marquee already makes.
    func testAFreeResizeClampsAtEveryBorder() {
        let farTopRight = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 5000, y: 5000), within: bounds, lock: nil
        )
        assertRect(farTopRight.rect, equals: CGRect(x: 300, y: 250, width: 1140, height: 650))

        let farBottomLeft = SelectionAdjustment.resized(
            selection, handle: .bottomLeft, to: CGPoint(x: -5000, y: -5000), within: bounds, lock: nil
        )
        assertRect(farBottomLeft.rect, equals: CGRect(x: 0, y: 0, width: 780, height: 520))

        for handle in SelectionHandle.allCases {
            for point in [CGPoint(x: -9000, y: -9000), CGPoint(x: 9000, y: 9000), CGPoint(x: -9000, y: 9000)] {
                let rect = SelectionAdjustment.resized(selection, handle: handle, to: point, within: bounds, lock: nil).rect
                assertInsideBounds(rect, "\(handle) → \(point)")
            }
        }
    }

    /// A handle dragged past its anchor flips the rectangle through it instead of collapsing, and
    /// the returned handle names the grip the pointer is **now** holding. Stage B adopts that
    /// handle for the rest of the drag; keeping the original would anchor to a corner the pointer
    /// has already crossed and make the rectangle jump on the next event.
    func testDraggingAHandlePastItsAnchorFlipsTheRectAndRenamesTheGrip() {
        let sideways = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 100, y: 385), within: bounds, lock: nil
        )
        assertRect(sideways.rect, equals: CGRect(x: 100, y: 250, width: 200, height: 270))
        XCTAssertEqual(sideways.handle, .left, "the right handle dragged past the left edge is now the left one")

        let diagonal = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 100, y: 100), within: bounds, lock: nil
        )
        assertRect(diagonal.rect, equals: CGRect(x: 100, y: 100, width: 200, height: 150))
        XCTAssertEqual(diagonal.handle, .bottomLeft)

        let vertical = SelectionAdjustment.resized(
            selection, handle: .bottom, to: CGPoint(x: 540, y: 700), within: bounds, lock: nil
        )
        assertRect(vertical.rect, equals: CGRect(x: 300, y: 520, width: 480, height: 180))
        XCTAssertEqual(vertical.handle, .top)

        // One axis crossing, one not: only that axis's half of the name changes.
        let halfFlip = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 100, y: 700), within: bounds, lock: nil
        )
        XCTAssertEqual(halfFlip.handle, .topLeft)
    }

    /// A resize cannot shrink the selection below `minimumSize` on either axis — the same number
    /// phase one refuses a drag under, so the two phases agree about what is too small to be a
    /// selection at all. The floor applies on whichever side of the anchor the pointer is on.
    func testAFreeResizeCannotShrinkBelowTheMinimumSize() {
        XCTAssertEqual(SelectionAdjustment.minimumSize, 4, "the floor is SelectionOverlayView.minimumDragDistance, per axis")

        let barelyMoved = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 302, y: 385), within: bounds, lock: nil
        )
        assertRect(barelyMoved.rect, equals: CGRect(x: 300, y: 250, width: 4, height: 270))
        XCTAssertEqual(barelyMoved.handle, .right)

        let onTheAnchor = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 300, y: 385), within: bounds, lock: nil
        )
        XCTAssertEqual(onTheAnchor.rect.width, 4, accuracy: accuracy)
        XCTAssertEqual(onTheAnchor.handle, .right, "a pointer sitting on the anchor keeps the grip it had")

        let justPast = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 298, y: 385), within: bounds, lock: nil
        )
        assertRect(justPast.rect, equals: CGRect(x: 296, y: 250, width: 4, height: 270), "the floor applies after a flip too")
        XCTAssertEqual(justPast.handle, .left)

        let corner = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 301, y: 251), within: bounds, lock: nil
        )
        XCTAssertEqual(corner.rect.width, 4, accuracy: accuracy)
        XCTAssertEqual(corner.rect.height, 4, accuracy: accuracy)
    }

    // MARK: - Ratio-locked resize

    /// Every preset, dragged by every corner, keeps the anchor corner exactly where it was and
    /// comes back on its ratio. The arithmetic is `AspectRatioLock`'s (its own file tests it); what
    /// is asserted here is that each handle hands it the right anchor.
    func testALockedCornerResizeKeepsItsAnchorFixedAndTheRatioIntact() {
        for lock in everyPreset {
            for handle in SelectionHandle.corners {
                let anchor = handle.anchor(in: selection)
                // Pull the handle 90 points further out along both axes, away from its anchor.
                let centre = handle.center(in: selection)
                let outward = CGPoint(
                    x: centre.x + (centre.x < anchor.x ? -90 : 90),
                    y: centre.y + (centre.y < anchor.y ? -90 : 90)
                )
                let result = SelectionAdjustment.resized(
                    selection, handle: handle, to: outward, within: bounds, lock: lock
                )
                XCTAssertEqual(
                    result.rect.width / result.rect.height,
                    lock.widthOverHeight,
                    accuracy: accuracy,
                    "\(lock.title) via \(handle)"
                )
                XCTAssertTrue(
                    cornerIsPresent(anchor, in: result.rect),
                    "\(lock.title) via \(handle) moved its anchor \(anchor): \(result.rect)"
                )
                XCTAssertEqual(result.handle, handle, "growing outward does not flip")
                assertInsideBounds(result.rect, "\(lock.title) via \(handle)")
            }
        }
    }

    /// A locked corner drag off the edge of the display is scaled down about its anchor with the
    /// ratio intact, rather than clamping the pointer and bending the ratio.
    func testALockedCornerResizeIsScaledDownToFitTheDisplay() {
        let nearTheEdge = CGRect(x: 1240, y: 250, width: 160, height: 90) // 16:9, 200pt from the right border
        let result = SelectionAdjustment.resized(
            nearTheEdge, handle: .topRight, to: CGPoint(x: 5000, y: 5000), within: bounds, lock: .landscape16x9
        )
        XCTAssertEqual(result.rect.width, 200, accuracy: accuracy, "capped by the room to the right")
        XCTAssertEqual(result.rect.height, 200 * 9.0 / 16.0, accuracy: accuracy, "and the ratio caps the height with it")
        assertInsideBounds(result.rect)
    }

    /// A locked corner dragged past its anchor flips exactly as a free one does, ratio intact, and
    /// renames the grip.
    func testALockedCornerResizeFlipsThroughItsAnchor() {
        let result = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 100, y: 100), within: bounds, lock: .square
        )
        assertRect(result.rect, equals: CGRect(x: 100, y: 50, width: 200, height: 200))
        XCTAssertEqual(result.handle, .bottomLeft)
    }

    /// **The edge-handle rule under a lock**: the anchor edge holds and the rect grows
    /// symmetrically about that edge's midpoint, so the perpendicular edges travel by equal
    /// amounts. Pinning one of them instead would turn a straight vertical drag into a sideways
    /// slide whose direction depends on which edge the user cannot see.
    func testALockedEdgeResizeGrowsSymmetricallyAboutItsAnchorEdge() {
        let result = SelectionAdjustment.resized(
            selection, handle: .top, to: CGPoint(x: 1000, y: 700), within: bounds, lock: .square
        )
        assertRect(result.rect, equals: CGRect(x: 315, y: 250, width: 450, height: 450))
        XCTAssertEqual(result.rect.minY, selection.minY, accuracy: accuracy, "the anchor edge holds")
        XCTAssertEqual(result.rect.midX, selection.midX, accuracy: accuracy, "and the width is centred on it")
        XCTAssertEqual(result.handle, .top)

        // The pointer's other coordinate is ignored: an edge handle is driven by its own axis only.
        let elsewhere = SelectionAdjustment.resized(
            selection, handle: .top, to: CGPoint(x: 20, y: 700), within: bounds, lock: .square
        )
        assertRect(elsewhere.rect, equals: result.rect, "only the driven axis of the pointer counts")

        // The mirror case, driven horizontally.
        let sideways = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 700, y: 0), within: bounds, lock: .landscape16x9
        )
        XCTAssertEqual(sideways.rect.minX, selection.minX, accuracy: accuracy, "the left edge is the anchor")
        XCTAssertEqual(sideways.rect.width, 400, accuracy: accuracy)
        XCTAssertEqual(sideways.rect.height, 400 * 9.0 / 16.0, accuracy: accuracy)
        XCTAssertEqual(sideways.rect.midY, selection.midY, accuracy: accuracy, "centred on the anchor edge's midpoint")
    }

    /// The symmetric growth is fitted to the display in **both** directions at once: half the
    /// width has to clear each side of the anchor edge's midpoint, so a selection near a border
    /// stops at the tighter of the two, ratio intact.
    func testALockedEdgeResizeIsFittedToTheNarrowerSideOfItsAnchor() {
        let nearTheLeft = CGRect(x: 20, y: 100, width: 160, height: 90) // 16:9, midX = 100
        let result = SelectionAdjustment.resized(
            nearTheLeft, handle: .top, to: CGPoint(x: 100, y: 500), within: bounds, lock: .landscape16x9
        )
        XCTAssertEqual(result.rect.minX, 0, accuracy: accuracy, "half the width is capped by the room to the left")
        XCTAssertEqual(result.rect.width, 200, accuracy: accuracy)
        XCTAssertEqual(result.rect.height, 200 * 9.0 / 16.0, accuracy: accuracy)
        XCTAssertEqual(result.rect.minY, 100, accuracy: accuracy, "the anchor edge still holds")
        assertInsideBounds(result.rect)
    }

    /// A locked edge handle dragged through its anchor edge flips like every other grip.
    func testALockedEdgeResizeFlipsThroughItsAnchorEdge() {
        let result = SelectionAdjustment.resized(
            selection, handle: .top, to: CGPoint(x: 600, y: 100), within: bounds, lock: .square
        )
        assertRect(result.rect, equals: CGRect(x: 465, y: 100, width: 150, height: 150))
        XCTAssertEqual(result.handle, .bottom)
    }

    /// The floor holds under a lock too, and it is the smallest rectangle that clears
    /// `minimumSize` on **both** axes at that ratio — not `minimumSize` on the short side and a
    /// hair on the other, which is the exact shape the floor exists to forbid.
    func testALockedResizeCannotShrinkBelowTheMinimumSize() {
        let corner = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 301, y: 251), within: bounds, lock: .landscape16x9
        )
        XCTAssertEqual(corner.rect.height, 4, accuracy: accuracy)
        XCTAssertEqual(corner.rect.width, 4 * 16.0 / 9.0, accuracy: accuracy)
        XCTAssertEqual(corner.rect.width / corner.rect.height, 16.0 / 9.0, accuracy: accuracy)
        XCTAssertEqual(corner.rect.minX, selection.minX, accuracy: accuracy, "the anchor still holds at the floor")
        XCTAssertEqual(corner.rect.minY, selection.minY, accuracy: accuracy)

        let edge = SelectionAdjustment.resized(
            selection, handle: .top, to: CGPoint(x: 540, y: 251), within: bounds, lock: .portrait9x16
        )
        XCTAssertEqual(edge.rect.width, 4, accuracy: accuracy)
        XCTAssertEqual(edge.rect.height, 4 * 16.0 / 9.0, accuracy: accuracy)

        for lock in everyPreset {
            for handle in SelectionHandle.allCases {
                let rect = SelectionAdjustment.resized(
                    selection, handle: handle, to: handle.anchor(in: selection), within: bounds, lock: lock
                ).rect
                XCTAssertGreaterThanOrEqual(
                    rect.width + accuracy, SelectionAdjustment.minimumSize, "\(lock.title) via \(handle) width"
                )
                XCTAssertGreaterThanOrEqual(
                    rect.height + accuracy, SelectionAdjustment.minimumSize, "\(lock.title) via \(handle) height"
                )
            }
        }
    }

    /// A `.custom` ratio no rectangle could satisfy falls back to a free resize rather than
    /// producing something undefined — the same fallback `AspectRatioLock.constrainedRect` makes
    /// for the same input, made here too because this file divides by the ratio itself.
    func testAnUnusableLockFallsBackToAFreeResize() {
        let free = SelectionAdjustment.resized(
            selection, handle: .topRight, to: CGPoint(x: 900, y: 700), within: bounds, lock: nil
        )
        for ratio: CGFloat in [0, -2, .nan, .infinity] {
            let result = SelectionAdjustment.resized(
                selection,
                handle: .topRight,
                to: CGPoint(x: 900, y: 700),
                within: bounds,
                lock: .custom(widthOverHeight: ratio)
            )
            assertRect(result.rect, equals: free.rect, "ratio \(ratio)")
            XCTAssertEqual(result.handle, free.handle, "ratio \(ratio)")
        }
    }

    // MARK: - Degenerate input

    /// A non-finite pointer leaves the selection untouched. There is no sane rectangle to build
    /// from a NaN, and propagating one would poison the selection for the rest of the session.
    func testANonFinitePointerLeavesTheSelectionUntouched() {
        for point in [CGPoint(x: CGFloat.nan, y: 400), CGPoint(x: 400, y: CGFloat.infinity)] {
            let result = SelectionAdjustment.resized(
                selection, handle: .topRight, to: point, within: bounds, lock: nil
            )
            assertRect(result.rect, equals: selection, "\(point)")
            XCTAssertEqual(result.handle, .topRight)
        }
    }

    /// A `bounds` with no area is a display the overlay never got a real frame for: it means "no
    /// constraint", not "squeeze everything to nothing". Same reading `AspectRatioLock` gives the
    /// same input.
    func testAnEmptyBoundsIsNoConstraintRatherThanACollapsingOne() {
        let resized = SelectionAdjustment.resized(
            selection, handle: .right, to: CGPoint(x: 5000, y: 385), within: .zero, lock: nil
        )
        assertRect(resized.rect, equals: CGRect(x: 300, y: 250, width: 4700, height: 270))

        let moved = SelectionAdjustment.moved(selection, by: CGSize(width: 5000, height: 0), within: .zero)
        assertRect(moved, equals: CGRect(x: 5300, y: 250, width: 480, height: 270))
    }

    // MARK: - Moving

    /// A move translates and never resizes, and it **slides** along a border it is pushed against
    /// rather than stopping dead: the axis that still has room keeps tracking the pointer, which is
    /// how every window drag on macOS behaves.
    func testAMoveSlidesAlongEachBorderWithoutChangingSize() {
        let cases: [(CGSize, CGRect, String)] = [
            (CGSize(width: -1000, height: 50), CGRect(x: 0, y: 300, width: 480, height: 270), "left border"),
            (CGSize(width: 1000, height: -50), CGRect(x: 960, y: 200, width: 480, height: 270), "right border"),
            (CGSize(width: 50, height: -1000), CGRect(x: 350, y: 0, width: 480, height: 270), "bottom border"),
            (CGSize(width: -50, height: 1000), CGRect(x: 250, y: 630, width: 480, height: 270), "top border"),
            (CGSize(width: 60, height: 40), CGRect(x: 360, y: 290, width: 480, height: 270), "no border at all"),
        ]
        for (delta, expected, name) in cases {
            let moved = SelectionAdjustment.moved(selection, by: delta, within: bounds)
            assertRect(moved, equals: expected, name)
            XCTAssertEqual(moved.width, selection.width, accuracy: accuracy, "\(name): the size must not change")
            XCTAssertEqual(moved.height, selection.height, accuracy: accuracy, "\(name): the size must not change")
            assertInsideBounds(moved, name)
        }
    }

    /// Pushed into a corner both axes clamp at once, and the selection keeps its size — a move
    /// that cannot fit stops, it does not trim what the user had already framed.
    func testAMoveClampsBothAxesAtOnceInACorner() {
        let bottomLeft = SelectionAdjustment.moved(selection, by: CGSize(width: -9000, height: -9000), within: bounds)
        assertRect(bottomLeft, equals: CGRect(x: 0, y: 0, width: 480, height: 270))

        let topRight = SelectionAdjustment.moved(selection, by: CGSize(width: 9000, height: 9000), within: bounds)
        assertRect(topRight, equals: CGRect(x: 960, y: 630, width: 480, height: 270))
    }

    /// A rectangle bigger than the display cannot be fitted, so it is pinned at the low corner
    /// instead of being shrunk. The overlay cannot produce one, but a caller could, and a resize
    /// hidden inside a *move* would be the worst possible answer.
    func testARectLargerThanTheDisplayIsPinnedRatherThanShrunk() {
        let oversized = CGRect(x: -100, y: -50, width: 2000, height: 1000)
        let moved = SelectionAdjustment.moved(oversized, by: CGSize(width: 300, height: 300), within: bounds)
        assertRect(moved, equals: CGRect(x: 0, y: 0, width: 2000, height: 1000))
    }

    /// A non-finite delta is refused rather than translated into a rectangle nobody can reason
    /// about.
    func testANonFiniteMoveIsRefused() {
        let moved = SelectionAdjustment.moved(selection, by: CGSize(width: CGFloat.nan, height: 10), within: bounds)
        assertRect(moved, equals: selection)
    }

    // MARK: - The whole surface

    /// A sweep: every handle, every lock, pointers well outside the display in every direction.
    /// Whatever the answer is, it is a finite, non-negative rectangle inside `bounds` holding a
    /// grip that exists. This is the invariant the overlay depends on to keep drawing at all.
    func testEveryHandleAndLockAlwaysProducesAUsableRectInsideTheDisplay() {
        let locks: [AspectRatioLock?] = [nil] + everyPreset.map { Optional($0) }
        let points = [
            CGPoint(x: -3000, y: -3000), CGPoint(x: 3000, y: 3000),
            CGPoint(x: -3000, y: 3000), CGPoint(x: 3000, y: -3000),
            CGPoint(x: 0, y: 0), CGPoint(x: 1440, y: 900), CGPoint(x: 540, y: 385),
        ]
        for lock in locks {
            for handle in SelectionHandle.allCases {
                for point in points {
                    let label = "\(lock?.title ?? "free") via \(handle) → \(point)"
                    let result = SelectionAdjustment.resized(
                        selection, handle: handle, to: point, within: bounds, lock: lock
                    )
                    XCTAssertTrue(result.rect.width.isFinite && result.rect.height.isFinite, label)
                    XCTAssertGreaterThanOrEqual(result.rect.width, 0, label)
                    XCTAssertGreaterThanOrEqual(result.rect.height, 0, label)
                    assertInsideBounds(result.rect, label)
                    XCTAssertTrue(SelectionHandle.allCases.contains(result.handle), label)
                }
            }
        }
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

    private func assertInsideBounds(
        _ rect: CGRect,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(rect.minX, bounds.minX - accuracy, "minX \(message)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY - accuracy, "minY \(message)", file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX + accuracy, "maxX \(message)", file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, bounds.maxY + accuracy, "maxY \(message)", file: file, line: line)
    }

    /// Whether `corner` is one of `rect`'s four corners, within `accuracy`.
    private func cornerIsPresent(_ corner: CGPoint, in rect: CGRect) -> Bool {
        let xs = [rect.minX, rect.maxX]
        let ys = [rect.minY, rect.maxY]
        return xs.contains { abs($0 - corner.x) <= accuracy } && ys.contains { abs($0 - corner.y) <= accuracy }
    }
}
