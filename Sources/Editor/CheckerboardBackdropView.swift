import AppKit

/// Pure tile layout for the checkerboard backdrop (issue #175): given a rect, produces the grid of
/// fixed-size tiles needed to cover it, each carrying whether it is the "primary" or "secondary"
/// shade. Kept separate from `CheckerboardBackdropView.draw(_:)` so the alternating pattern —
/// exactly the kind of thing an off-by-one turns into a doubled row or a seam — is checkable
/// without a live view or a screenshot.
enum CheckerboardGeometry {
    struct Tile: Equatable {
        let rect: CGRect
        let isPrimary: Bool
    }

    /// Tiles are anchored to the rect's own coordinate origin `(0, 0)`, not to `rect.origin` —
    /// the backdrop view this feeds is a fixed (never-scrolled, never-magnified) sibling of the
    /// scroll view, so `(0, 0)` is always the same physical corner of the window; anchoring to it
    /// rather than to whatever rect happens to be passed keeps a given square the same shade
    /// across resizes instead of the pattern sliding around.
    static func tiles(covering rect: CGRect, tileSize: CGFloat) -> [Tile] {
        guard tileSize > 0, rect.width > 0, rect.height > 0 else { return [] }

        let startColumn = Int(floor(rect.minX / tileSize))
        let endColumn = Int(ceil(rect.maxX / tileSize))
        let startRow = Int(floor(rect.minY / tileSize))
        let endRow = Int(ceil(rect.maxY / tileSize))
        guard startColumn < endColumn, startRow < endRow else { return [] }

        var tiles: [Tile] = []
        tiles.reserveCapacity((endColumn - startColumn) * (endRow - startRow))
        for row in startRow..<endRow {
            for column in startColumn..<endColumn {
                let tileRect = CGRect(
                    x: CGFloat(column) * tileSize,
                    y: CGFloat(row) * tileSize,
                    width: tileSize,
                    height: tileSize
                )
                tiles.append(Tile(rect: tileRect, isPrimary: (column + row).isMultiple(of: 2)))
            }
        }
        return tiles
    }

    /// Just the secondary-shade tile rects covering `rect` — what `CheckerboardBackdropView.draw(_:)`
    /// actually needs. Filtering here, once, rather than at the call site keeps the grid math in
    /// exactly one place; `tiles(covering:tileSize:)` itself is unchanged and still what the tests
    /// above exercise directly.
    static func secondaryTileRects(covering rect: CGRect, tileSize: CGFloat) -> [CGRect] {
        tiles(covering: rect, tileSize: tileSize).compactMap { $0.isPrimary ? nil : $0.rect }
    }
}

/// The editor's empty-canvas backdrop (issue #175): a quiet, appearance-aware checkerboard behind
/// the picture, replacing the flat `Theme.Color.ground` field the window used to paint there. See
/// `EditorWindowController.buildContent()` for why the plain field it replaces was wrong.
///
/// A plain `NSView` sibling of `scrollView`, added to `container` *before* it (so it sits behind,
/// in z-order) — not an `NSColor(patternImage:)` assigned to `scrollView.backgroundColor`. Two
/// reasons:
///
/// - **Appearance tracking.** A pattern-image `NSColor` bakes its bitmap once; it does not
///   re-resolve on a light ↔ dark switch the way a dynamic `NSColor` does, so it would need its
///   own separate refresh plumbing. A view's `draw(_:)` already gets the right per-appearance
///   colors for free — the same mechanism `CanvasView.drawImageEdge(in:)` relies on — and needs
///   only the same explicit `needsDisplay` nudge on `viewDidChangeEffectiveAppearance` that view
///   already uses, because AppKit does not call `draw(_:)` on its own just for an appearance change.
/// - **Zoom independence.** `scrollView.backgroundColor` paints inside the clip view, whose bounds
///   are the *magnified* document coordinate space — a checker tiled there would grow with zoom,
///   which is exactly the "checker reads as content" failure the issue calls out. This view's frame
///   is pinned by Auto Layout to the same area the scroll view occupies, but nothing about
///   `NSScrollView.magnification` ever touches it: it is a fixed sibling, not part of the
///   scrolled/magnified hierarchy, so its own bounds — and therefore the tiles drawn in them — stay
///   in real window points at every zoom level.
final class CheckerboardBackdropView: NSView {
    /// Tile edge, in points. ~8pt reads as a quiet texture rather than a hard check (issue #175);
    /// Shottr's own backdrop is barely-there, and this is meant to read the same way. The two tile
    /// colors themselves are `Theme.Color.checkerTile`/`checkerTileAlt` — raw hex lives only in
    /// `Theme.swift`, never here (see that file's own header comment).
    static let tileSize: CGFloat = 8

    /// One `setFillColor` for the *whole* dirty rect, then one more for every secondary tile at
    /// once (`ctx.fill(_:)` over an array), rather than a `setFillColor`+`fill` pair per tile. A
    /// resize marks the entire view dirty via `setFrameSize` below, and an editor window around
    /// 1200×800pt at an 8pt tile is on the order of 15,000 tiles — switching fill color that many
    /// times, on every frame of a live resize, is real, measurable overhead for a visual result
    /// that two fills produce identically: the primary fill covers every pixel first, and the
    /// secondary tiles are stamped on top of exactly the squares that need to differ.
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(Theme.Color.checkerTile.cgColor)
        ctx.fill(dirtyRect)

        let secondaryRects = CheckerboardGeometry.secondaryTileRects(covering: dirtyRect, tileSize: Self.tileSize)
        guard !secondaryRects.isEmpty else { return }
        ctx.setFillColor(Theme.Color.checkerTileAlt.cgColor)
        ctx.fill(secondaryRects)
    }

    /// Same trap `CanvasView.drawImageEdge(in:)` documents: the colors above resolve correctly the
    /// moment `draw(_:)` runs, because AppKit sets the current drawing appearance for that pass,
    /// but nothing calls `draw(_:)` on its own just because the system appearance flipped while
    /// this view sat idle behind an open editor window — ask for a redraw explicitly.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Mirrors `WindowEdgeOverlay.setFrameSize(_:)` in `EditorWindowController.swift`: the window
    /// is layer-backed (the zoom badge's layer propagates upward), and a layer-backed view is not
    /// repainted on a bounds change by default — resizing the window would otherwise stretch the
    /// last-drawn tiles instead of retiling them at their fixed point size.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }
}
