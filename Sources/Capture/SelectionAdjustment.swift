import CoreGraphics
import Foundation

// MARK: - Handles

/// One of the eight grips on a region selection that is waiting to be confirmed (issue #322).
///
/// **Unflipped point space, like everything else in the overlay.** `SelectionOverlayView` has
/// `isFlipped == false`, so `bounds.minY` is the *bottom* edge of the display and y grows upward:
/// `.top` is therefore `maxY` and `.bottom` is `minY`. Getting that backwards is invisible in a
/// screenshot of a symmetric rectangle and obvious the moment someone drags one handle, which is
/// why the sides are spelled out here rather than left to the reader.
///
/// A handle is described by which end of each axis it drives — see `horizontal` / `vertical`. That
/// is not decoration: it is what lets one arithmetic path serve all eight, and it is how a flipped
/// rect re-names the handle the pointer is still holding (`SelectionAdjustment.Resize`).
enum SelectionHandle: Equatable, Sendable, CaseIterable {
    case topLeft
    case top
    case topRight
    case left
    case right
    case bottomLeft
    case bottom
    case bottomRight

    /// Which end of one axis a handle drives: the low end (`minX` / `minY`) or the high end
    /// (`maxX` / `maxY`). `nil` for the axis a handle does not drive at all — `.top` spans the
    /// full width and owns no x edge.
    enum Side: Equatable, Sendable {
        case low
        case high

        var opposite: Side { self == .low ? .high : .low }
    }

    /// The four corners, in the order the overlay draws them. Corners are listed apart from the
    /// edges because hit-testing has to try them **first**: their targets overlap the edges' at
    /// every rect size, and a user aiming at a corner who lands on an edge resizes one axis when
    /// they meant two.
    static let corners: [SelectionHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
    /// The four edge midpoints, likewise in drawing order.
    static let edges: [SelectionHandle] = [.top, .bottom, .left, .right]

    /// The x edge this handle moves, or `nil` when it moves neither (`.top` / `.bottom`).
    var horizontal: Side? {
        switch self {
        case .topLeft, .left, .bottomLeft: .low
        case .topRight, .right, .bottomRight: .high
        case .top, .bottom: nil
        }
    }

    /// The y edge this handle moves, or `nil` when it moves neither (`.left` / `.right`).
    /// `.high` is `maxY`, which in this unflipped space is the *top* of the display.
    var vertical: Side? {
        switch self {
        case .bottomLeft, .bottom, .bottomRight: .low
        case .topLeft, .top, .topRight: .high
        case .left, .right: nil
        }
    }

    var isCorner: Bool { horizontal != nil && vertical != nil }

    /// The handle that drives these two ends, or `nil` for the one combination that names no
    /// handle (neither axis). This is the inverse of `horizontal`/`vertical`, and it is what a
    /// flip goes through: a rect dragged inside-out keeps the pointer on *a* handle, just not the
    /// one it started on, and that handle is found by rebuilding it from the sides the rect ended
    /// up with.
    init?(horizontal: Side?, vertical: Side?) {
        guard let match = Self.allCases.first(where: {
            $0.horizontal == horizontal && $0.vertical == vertical
        }) else { return nil }
        self = match
    }

    /// Where this handle is drawn on `rect` — a corner for the four corners, an edge midpoint for
    /// the other four.
    func center(in rect: CGRect) -> CGPoint {
        CGPoint(
            x: Self.coordinate(horizontal, low: rect.minX, high: rect.maxX, middle: rect.midX),
            y: Self.coordinate(vertical, low: rect.minY, high: rect.maxY, middle: rect.midY)
        )
    }

    /// The point that must not move while this handle is dragged.
    ///
    /// For a corner that is the **opposite corner** — deliberately the same notion
    /// `AspectRatioLock.constrainedRect(from:to:within:)` documents at its `anchor` parameter, so
    /// a ratio-locked corner resize is that function called with this point and nothing else.
    ///
    /// For an edge handle it is the **midpoint of the opposite edge**. The whole opposite edge
    /// stays put in a free resize (only one coordinate of this point is consulted there), but the
    /// midpoint is the honest answer under a ratio lock, where the rect has to widen or narrow
    /// about *something* while the anchor edge itself holds — see
    /// `SelectionAdjustment.resized(_:handle:to:within:lock:)`.
    func anchor(in rect: CGRect) -> CGPoint {
        CGPoint(
            x: Self.coordinate(horizontal?.opposite, low: rect.minX, high: rect.maxX, middle: rect.midX),
            y: Self.coordinate(vertical?.opposite, low: rect.minY, high: rect.maxY, middle: rect.midY)
        )
    }

    private static func coordinate(_ side: Side?, low: CGFloat, high: CGFloat, middle: CGFloat) -> CGFloat {
        switch side {
        case .low: low
        case .high: high
        case nil: middle
        }
    }
}

// MARK: - The adjustment arithmetic

/// The geometry of the second phase of a region capture (issue #322): once the marquee is
/// released, the rectangle stays on screen and can be nudged — grabbed by a handle to resize, by
/// its middle to move — until Return commits it or Esc throws it away.
///
/// **Why this is a type of its own.** `SelectionOverlayView`'s hit-testing and drawing need a live
/// window server, so nothing that happens inside them can be unit-tested; the pure arithmetic can.
/// The same split `AspectRatioLock` already made for the ratio constraint, for the same reason and
/// with the same rule: this file calls out to `AspectRatioLock`, the view calls in, and nothing
/// here reaches back into AppKit.
///
/// **Points, never pixels** — the overlay view's own point space, exactly as `AspectRatioLock`
/// works in, and unflipped (`.top` is `maxY`). The pixel crop is still derived from the display
/// mode afterwards.
enum SelectionAdjustment {

    // MARK: Constants

    /// The floor a resize cannot push either axis below, in points.
    ///
    /// The same number as `SelectionOverlayView.minimumDragDistance`, per axis, so that phase one
    /// and phase two agree: a drag shorter than this is refused as a stray click, and a rectangle
    /// that survived that test can then not be resized down into a shape phase one would have
    /// thrown away. A larger floor would be arbitrary (why 10 and not 12?), and a smaller one lets
    /// the user produce a selection they cannot see, aim at, or usefully capture.
    ///
    /// It yields to `bounds`: where the display physically cannot host a rectangle this big in the
    /// direction being dragged, the clamp wins and the result is smaller. Staying on the display
    /// is a hard constraint; the floor is a usability one.
    static let minimumSize: CGFloat = 4

    /// How far from a handle's centre a press still counts as grabbing it, in points, when the
    /// caller does not say.
    ///
    /// Deliberately larger than the dot the overlay draws: the handle furniture is a visual
    /// affordance, the hit area is what the hand is actually aiming at, and every macOS resize
    /// grip is more generous than it looks. `SelectionOverlayView` passes its own value if the
    /// drawn size ever changes; nothing here depends on the two agreeing.
    static let defaultHandleTolerance: CGFloat = 10

    /// Guard band for "is this coordinate the anchor's own", so a rect whose edge sits on the
    /// anchor is not read as having flipped through it by a float's worth of rounding.
    private static let epsilon: CGFloat = 1e-9

    // MARK: What a press means

    /// What the pointer has hold of at `point`.
    ///
    /// Three cases and not two, because "outside" is not "nothing": the overlay treats a press
    /// outside the pending selection as the start of a *new* marquee, which is the only way back
    /// out of a rectangle drawn in the wrong place without cancelling the capture.
    enum Grab: Equatable, Sendable {
        case handle(SelectionHandle)
        case interior
        case outside
    }

    /// A resize's result: the new rectangle, and the handle the pointer is holding **after** it.
    ///
    /// The handle is returned rather than assumed because a drag past the anchor flips the rect,
    /// and the grip under the pointer then names a different corner — pull the top-right handle
    /// down and left past the bottom-left one and the pointer is now holding the bottom-left. The
    /// caller must adopt `handle` as the active grip for the rest of the drag; keeping the
    /// original makes the rectangle jump on the next mouse-moved event, because the arithmetic
    /// would anchor to a corner the pointer has already crossed.
    struct Resize: Equatable, Sendable {
        var rect: CGRect
        var handle: SelectionHandle
    }

    /// Which handle, if any, a press at `point` grabs.
    ///
    /// Three rules, in this order:
    ///
    /// 1. **Corners win.** They are tried before the edges, so where the two targets overlap — and
    ///    at every rect size they do — the press resizes both axes, which is what someone aiming
    ///    at a corner asked for. Among corners the *nearest* wins, which is what keeps a rectangle
    ///    smaller than the handle furniture from answering every press with the same corner.
    /// 2. **The target reaches outside the rect**, by `tolerance` on each side. Aiming at a corner
    ///    routinely lands a few points beyond it, and a hit area that stopped at the border would
    ///    read as the handle being broken rather than as the press having missed.
    /// 3. **An edge is grabbable along its whole length**, minus the stretch the two corners have
    ///    claimed. That falls out of rule 1 for free and it is what a resize UI is expected to do;
    ///    it also means that on a rectangle too small for the corner zones to leave anything over,
    ///    the edges simply stop existing, rather than fighting the corners for the same points.
    static func handle(
        at point: CGPoint,
        of rect: CGRect,
        tolerance: CGFloat = defaultHandleTolerance
    ) -> SelectionHandle? {
        let rect = rect.standardized
        let tolerance = max(0, tolerance)
        guard point.x.isFinite, point.y.isFinite else { return nil }
        guard point.x >= rect.minX - tolerance, point.x <= rect.maxX + tolerance,
              point.y >= rect.minY - tolerance, point.y <= rect.maxY + tolerance
        else { return nil }

        var nearestCorner: (handle: SelectionHandle, distance: CGFloat)?
        for handle in SelectionHandle.corners {
            let centre = handle.center(in: rect)
            guard abs(point.x - centre.x) <= tolerance, abs(point.y - centre.y) <= tolerance else { continue }
            let distance = hypot(point.x - centre.x, point.y - centre.y)
            if distance < nearestCorner?.distance ?? .infinity {
                nearestCorner = (handle, distance)
            }
        }
        if let nearestCorner { return nearestCorner.handle }

        var nearestEdge: (handle: SelectionHandle, distance: CGFloat)?
        for handle in SelectionHandle.edges {
            guard let distance = edgeDistance(from: point, to: handle, of: rect, tolerance: tolerance) else { continue }
            if distance < nearestEdge?.distance ?? .infinity {
                nearestEdge = (handle, distance)
            }
        }
        return nearestEdge?.handle
    }

    /// How far `point` is from `handle`'s edge line, or `nil` when the press is not on that edge
    /// at all — off its line, or inside the stretch at either end that the corners own.
    private static func edgeDistance(
        from point: CGPoint,
        to handle: SelectionHandle,
        of rect: CGRect,
        tolerance: CGFloat
    ) -> CGFloat? {
        let line: CGFloat
        let across: CGFloat
        let along: CGFloat
        let alongLow: CGFloat
        let alongHigh: CGFloat

        if let side = handle.vertical {
            line = side == .low ? rect.minY : rect.maxY
            across = point.y
            along = point.x
            alongLow = rect.minX
            alongHigh = rect.maxX
        } else if let side = handle.horizontal {
            line = side == .low ? rect.minX : rect.maxX
            across = point.x
            along = point.y
            alongLow = rect.minY
            alongHigh = rect.maxY
        } else {
            return nil
        }

        let distance = abs(across - line)
        guard distance <= tolerance else { return nil }
        // The corners have already been offered this press and turned it down, so the ends of the
        // edge are theirs regardless: an edge with nothing left between them is not hittable.
        guard along >= alongLow + tolerance, along <= alongHigh - tolerance else { return nil }
        return distance
    }

    /// What a press at `point` means for a pending selection: a handle, a move, or the start of a
    /// fresh marquee. Handles are consulted first, so the ring of grips just outside the border
    /// belongs to them and not to the empty space around the rectangle.
    static func grab(
        at point: CGPoint,
        of rect: CGRect,
        tolerance: CGFloat = defaultHandleTolerance
    ) -> Grab {
        if let handle = handle(at: point, of: rect, tolerance: tolerance) {
            return .handle(handle)
        }
        return rect.standardized.contains(point) ? .interior : .outside
    }

    // MARK: Resizing

    /// The selection that dragging `handle` to `point` produces, and the handle the pointer holds
    /// afterwards.
    ///
    /// **Free (`lock == nil`).** A corner moves both of its edges; an edge handle moves *only* its
    /// own edge and leaves the other three exactly where they were — the rule the whole eight-grip
    /// affordance rests on, and the one a naive "rect from anchor to pointer" implementation
    /// silently breaks.
    ///
    /// **Ratio-locked, corner.** Straight through `AspectRatioLock.constrainedRect(from:to:within:)`
    /// with `handle.anchor(in:)` as the fixed corner. No ratio arithmetic is repeated here.
    ///
    /// **Ratio-locked, edge.** The awkward case, because a locked rect cannot move one edge alone
    /// — the perpendicular axis has to follow, and something must decide *where* it goes. The rule
    /// chosen: **the anchor edge holds and the rect grows symmetrically about that edge's
    /// midpoint**, so the two perpendicular edges move outward (or inward) by equal amounts. The
    /// alternative — pinning one perpendicular edge and letting the other travel — makes the same
    /// gesture behave differently depending on which of the two the user cannot see, and turns a
    /// pure vertical drag into a sideways slide. Symmetric growth keeps the rectangle where the
    /// user put it and is what every image editor's ratio-locked side handle does. This is the one
    /// place `constrainedRect` cannot be reused: it anchors a *corner*, and this construction
    /// anchors an edge and centres on it.
    ///
    /// **Flipping.** Dragging a handle past its anchor turns the rectangle inside out rather than
    /// collapsing it to nothing — the same behaviour a free marquee and a locked one already have.
    /// The rect comes back positive-sized and `Resize.handle` names the grip the pointer now holds,
    /// which the caller must adopt for the remainder of the drag (see `Resize`).
    ///
    /// The result is always inside `bounds` and never thinner than `minimumSize` on either axis,
    /// except where `bounds` itself is too small to allow both — the clamp wins there.
    ///
    /// A `bounds` with no area (a display the overlay never got a real frame for) is treated as no
    /// constraint at all rather than as a constraint that collapses everything, matching
    /// `AspectRatioLock`'s handling of the same input. A non-finite `point` returns the rectangle
    /// untouched: there is no sane rect to build from a NaN, and propagating one would poison the
    /// selection for the rest of the session.
    static func resized(
        _ rect: CGRect,
        handle: SelectionHandle,
        to point: CGPoint,
        within bounds: CGRect,
        lock: AspectRatioLock?
    ) -> Resize {
        let rect = rect.standardized
        let area = usableBounds(bounds)

        guard point.x.isFinite, point.y.isFinite else { return Resize(rect: rect, handle: handle) }

        guard let lock, lock.widthOverHeight.isFinite, lock.widthOverHeight > 0 else {
            // No lock, or a `.custom` ratio no rectangle could satisfy — behave like a free
            // resize rather than returning something nobody can reason about, the same fallback
            // `AspectRatioLock.constrainedRect` makes for the same input.
            return freeResize(rect, handle: handle, to: point, within: area)
        }

        return handle.isCorner
            ? lockedCornerResize(rect, handle: handle, to: point, within: area, lock: lock)
            : lockedEdgeResize(rect, handle: handle, to: point, within: area, lock: lock)
    }

    private static func freeResize(
        _ rect: CGRect,
        handle: SelectionHandle,
        to point: CGPoint,
        within area: CGRect
    ) -> Resize {
        let anchor = handle.anchor(in: rect)

        let horizontal: (start: CGFloat, length: CGFloat, side: SelectionHandle.Side?)
        if let side = handle.horizontal {
            let axis = resolveAxis(anchor: anchor.x, pointer: point.x, lower: area.minX, upper: area.maxX, staying: side)
            horizontal = (axis.start, axis.length, axis.side)
        } else {
            let kept = keptAxis(low: rect.minX, high: rect.maxX, lower: area.minX, upper: area.maxX)
            horizontal = (kept.start, kept.length, nil)
        }

        let vertical: (start: CGFloat, length: CGFloat, side: SelectionHandle.Side?)
        if let side = handle.vertical {
            let axis = resolveAxis(anchor: anchor.y, pointer: point.y, lower: area.minY, upper: area.maxY, staying: side)
            vertical = (axis.start, axis.length, axis.side)
        } else {
            let kept = keptAxis(low: rect.minY, high: rect.maxY, lower: area.minY, upper: area.maxY)
            vertical = (kept.start, kept.length, nil)
        }

        return Resize(
            rect: CGRect(x: horizontal.start, y: vertical.start, width: horizontal.length, height: vertical.length),
            handle: SelectionHandle(horizontal: horizontal.side, vertical: vertical.side) ?? handle
        )
    }

    /// One axis of a free resize: where the moving edge ends up, how long the rect is on that
    /// axis, and which side of the anchor it finished on (`.high` when the moving edge is above or
    /// to the right of the anchor — a change from `staying` is the flip).
    ///
    /// The pointer is clamped to the display first, the way an unlocked marquee already clamps it,
    /// and the length is then held between `minimumSize` and the room the anchor has on that side.
    /// A pointer sitting exactly on the anchor keeps the side it had, so a rect held still at the
    /// floor does not oscillate between the two orientations.
    private static func resolveAxis(
        anchor: CGFloat,
        pointer: CGFloat,
        lower: CGFloat,
        upper: CGFloat,
        staying: SelectionHandle.Side
    ) -> (start: CGFloat, length: CGFloat, side: SelectionHandle.Side) {
        let pointer = min(max(pointer, lower), upper)
        let roomHigh = max(0, upper - anchor)
        let roomLow = max(0, anchor - lower)
        func room(_ side: SelectionHandle.Side) -> CGFloat { side == .high ? roomHigh : roomLow }

        var side: SelectionHandle.Side = if pointer > anchor + epsilon {
            .high
        } else if pointer < anchor - epsilon {
            .low
        } else {
            staying
        }
        // Defensive, and only reachable with the anchor edge pressed against the display border:
        // the side the pointer picked has no room for even a minimum rectangle while the other
        // does, so flip rather than hand back something empty.
        if room(side) < minimumSize, room(side.opposite) >= minimumSize { side = side.opposite }

        let length = min(max(abs(pointer - anchor), minimumSize), room(side))
        return (side == .high ? anchor : anchor - length, length, side)
    }

    /// The axis an edge handle does not touch, carried through unchanged — intersected with the
    /// display only so a rect that arrived partly off-screen cannot leave through this function.
    /// For any selection already inside `bounds`, which is every one the overlay produces, this is
    /// the identity and the two perpendicular edges land on exactly the coordinates they had.
    private static func keptAxis(
        low: CGFloat,
        high: CGFloat,
        lower: CGFloat,
        upper: CGFloat
    ) -> (start: CGFloat, length: CGFloat) {
        let start = min(max(low, lower), upper)
        let end = max(min(high, upper), start)
        return (start, end - start)
    }

    private static func lockedCornerResize(
        _ rect: CGRect,
        handle: SelectionHandle,
        to point: CGPoint,
        within area: CGRect,
        lock: AspectRatioLock
    ) -> Resize {
        let anchor = handle.anchor(in: rect)
        var result = lock.constrainedRect(from: anchor, to: point, within: area)

        let horizontal = resolvedSide(low: result.minX, high: result.maxX, anchor: anchor.x, staying: handle.horizontal ?? .high)
        let vertical = resolvedSide(low: result.minY, high: result.maxY, anchor: anchor.y, staying: handle.vertical ?? .high)

        let floor = minimumLockedSize(for: lock)
        if result.width < floor.width - epsilon || result.height < floor.height - epsilon {
            // Re-drive the same function with a pointer placed exactly at the floor, so the fit
            // step still gets to shrink it if the display cannot host even that. Feeding it a
            // point rather than fixing up the rect keeps every ratio decision in one place.
            let target = CGPoint(
                x: anchor.x + (horizontal == .high ? floor.width : -floor.width),
                y: anchor.y + (vertical == .high ? floor.height : -floor.height)
            )
            result = lock.constrainedRect(from: anchor, to: target, within: area)
        }

        return Resize(rect: result, handle: SelectionHandle(horizontal: horizontal, vertical: vertical) ?? handle)
    }

    private static func lockedEdgeResize(
        _ rect: CGRect,
        handle: SelectionHandle,
        to point: CGPoint,
        within area: CGRect,
        lock: AspectRatioLock
    ) -> Resize {
        let ratio = lock.widthOverHeight
        let anchor = handle.anchor(in: rect)
        let pointer = clamp(point, to: area)
        let floor = minimumLockedSize(for: lock)

        if let staying = handle.vertical {
            // `.top` / `.bottom`: the drag drives the height, the ratio sets the width, and the
            // width is laid out symmetrically about the anchor edge's midpoint.
            let side = resolvedSide(pointer: pointer.y, anchor: anchor.y, staying: staying)
            var height = max(abs(pointer.y - anchor.y), floor.height)
            var width = height * ratio
            let fit = fitScale(
                primary: height,
                primaryRoom: side == .high ? area.maxY - anchor.y : anchor.y - area.minY,
                half: width / 2,
                halfRoom: min(anchor.x - area.minX, area.maxX - anchor.x)
            )
            width *= fit
            height *= fit
            return Resize(
                rect: CGRect(
                    x: anchor.x - width / 2,
                    y: side == .high ? anchor.y : anchor.y - height,
                    width: width,
                    height: height
                ),
                handle: SelectionHandle(horizontal: nil, vertical: side) ?? handle
            )
        }

        // `.left` / `.right`: the mirror of the above, driving the width instead.
        let staying = handle.horizontal ?? .high
        let side = resolvedSide(pointer: pointer.x, anchor: anchor.x, staying: staying)
        var width = max(abs(pointer.x - anchor.x), floor.width)
        var height = width / ratio
        let fit = fitScale(
            primary: width,
            primaryRoom: side == .high ? area.maxX - anchor.x : anchor.x - area.minX,
            half: height / 2,
            halfRoom: min(anchor.y - area.minY, area.maxY - anchor.y)
        )
        width *= fit
        height *= fit
        return Resize(
            rect: CGRect(
                x: side == .high ? anchor.x : anchor.x - width,
                y: anchor.y - height / 2,
                width: width,
                height: height
            ),
            handle: SelectionHandle(horizontal: side, vertical: nil) ?? handle
        )
    }

    /// How much a symmetric, ratio-locked edge resize has to be scaled down to fit the display:
    /// the driven axis measured from the anchor edge, and *half* the perpendicular one measured
    /// from the anchor edge's midpoint, since it grows in both directions at once. Scaling the
    /// whole rect — rather than clamping the pointer — is what keeps the ratio exact at the border,
    /// the same trade `AspectRatioLock` makes.
    private static func fitScale(primary: CGFloat, primaryRoom: CGFloat, half: CGFloat, halfRoom: CGFloat) -> CGFloat {
        var fit: CGFloat = 1
        if primary > 0 { fit = min(fit, max(0, primaryRoom) / primary) }
        if half > 0 { fit = min(fit, max(0, halfRoom) / half) }
        return min(1, max(0, fit))
    }

    /// The smallest rectangle with this ratio that clears `minimumSize` on **both** axes. Taking
    /// the floor on the short side alone would produce a rect whose long side is fine and whose
    /// short side is a hair, which is exactly the shape the floor exists to forbid.
    private static func minimumLockedSize(for lock: AspectRatioLock) -> CGSize {
        let ratio = lock.widthOverHeight
        let width = max(minimumSize, minimumSize * ratio)
        return CGSize(width: width, height: width / ratio)
    }

    /// Which side of `anchor` a finished rect ended up on, along one axis. One of `low`/`high` is
    /// the anchor's own coordinate for every corner-anchored rect, so the other one answers the
    /// question; a rect with no extent on this axis has not chosen a side and keeps `staying`.
    private static func resolvedSide(
        low: CGFloat,
        high: CGFloat,
        anchor: CGFloat,
        staying: SelectionHandle.Side
    ) -> SelectionHandle.Side {
        if high > anchor + epsilon { return .high }
        if low < anchor - epsilon { return .low }
        return staying
    }

    /// The same question asked of a pointer rather than a rect, for the edge-handle paths.
    private static func resolvedSide(
        pointer: CGFloat,
        anchor: CGFloat,
        staying: SelectionHandle.Side
    ) -> SelectionHandle.Side {
        if pointer > anchor + epsilon { return .high }
        if pointer < anchor - epsilon { return .low }
        return staying
    }

    // MARK: Moving

    /// `rect` translated by `delta` and held inside `bounds`, at exactly its original size.
    ///
    /// The rectangle **slides** along a border it is pushed against instead of stopping dead or
    /// giving up the component that still has room: clamping each axis independently is what makes
    /// a diagonal drag along the top of the display keep tracking sideways, which is how every
    /// window drag on macOS behaves and what a user pushing a selection into a corner expects.
    ///
    /// The size is never touched. A move that cannot fit is a move that stops, not a resize — the
    /// user asked for the same rectangle somewhere else, and quietly trimming it would lose part of
    /// a selection they had already framed. A rectangle larger than `bounds` (which the overlay
    /// cannot produce, but a caller could) is pinned to the low corner rather than centred, so at
    /// least its origin is somewhere predictable.
    static func moved(_ rect: CGRect, by delta: CGSize, within bounds: CGRect) -> CGRect {
        let rect = rect.standardized
        let area = usableBounds(bounds)
        guard delta.width.isFinite, delta.height.isFinite else { return rect }

        let x = min(max(rect.minX + delta.width, area.minX), max(area.minX, area.maxX - rect.width))
        let y = min(max(rect.minY + delta.height, area.minY), max(area.minY, area.maxY - rect.height))
        return CGRect(x: x, y: y, width: rect.width, height: rect.height)
    }

    // MARK: Helpers

    /// `bounds` as a constraint, or `CGRect.infinite` when it is not one.
    ///
    /// An empty or non-finite `bounds` means the caller has no display rectangle to offer, not
    /// that the selection must be squeezed into nothing — the same reading `AspectRatioLock` gives
    /// the same input. `.infinite` is finite arithmetic (`±CGFloat.greatestFiniteMagnitude / 2`),
    /// so every clamp below still evaluates and simply never bites.
    private static func usableBounds(_ bounds: CGRect) -> CGRect {
        let bounds = bounds.standardized
        guard bounds.width > 0, bounds.height > 0,
              bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite
        else { return .infinite }
        return bounds
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }
}
