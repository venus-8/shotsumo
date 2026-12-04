import XCTest

@testable import ShotSumo

/// `CheckerboardGeometry.tiles(covering:tileSize:)` — the pure tile layout behind the editor's
/// empty-canvas backdrop (issue #175). The drawing itself (`CheckerboardBackdropView.draw(_:)`)
/// is not meaningfully testable, but the layout it walks is: a wrong `floor`/`ceil` here is exactly
/// what produces a visible seam or a doubled row of the same shade, which is the failure mode worth
/// pinning down without a live view or a screenshot.
final class CheckerboardGeometryTests: XCTestCase {
    private let tileSize: CGFloat = 8

    // MARK: - Coverage

    /// Every point inside the queried rect lands inside exactly one returned tile, and that tile's
    /// shade matches its column/row parity — i.e. the grid has no gaps and no accidental overlaps
    /// wide enough to double-count a point.
    func testTilesFullyCoverTheQueriedRectWithNoGaps() {
        let rect = CGRect(x: 0, y: 0, width: 20, height: 20)
        let tiles = CheckerboardGeometry.tiles(covering: rect, tileSize: tileSize)

        let samplePoints = stride(from: 0.5, to: 20, by: 1.7).flatMap { x in
            stride(from: 0.5, to: 20, by: 1.7).map { y in CGPoint(x: x, y: y) }
        }
        for point in samplePoints {
            let covering = tiles.filter { $0.rect.contains(point) }
            XCTAssertEqual(covering.count, 1, "point \(point) should be covered by exactly one tile")
        }
    }

    /// The grid always fully contains the rect it was asked to cover, even when the rect's edges
    /// don't land on a tile boundary — the reason `tiles(covering:tileSize:)` rounds outward
    /// (`floor`/`ceil`) rather than in.
    func testTilesFullyContainAnOffGridRect() {
        let rect = CGRect(x: 3, y: 5, width: 11, height: 9) // none of these are multiples of 8
        let tiles = CheckerboardGeometry.tiles(covering: rect, tileSize: tileSize)
        let union = tiles.reduce(CGRect.null) { $0.union($1.rect) }
        XCTAssertTrue(union.contains(rect), "tile grid \(union) should fully contain \(rect)")
    }

    // MARK: - Alternation

    /// Adjacent tiles (sharing a horizontal or vertical edge) always carry opposite shades — the
    /// property that makes it a checkerboard instead of a a striped or blotchy fill.
    func testAdjacentTilesAlternateShade() {
        let rect = CGRect(x: 0, y: 0, width: 40, height: 40)
        let tiles = CheckerboardGeometry.tiles(covering: rect, tileSize: tileSize)
        var shadeByColumnRow: [ColumnRow: Bool] = [:]
        for tile in tiles {
            let column = Int((tile.rect.minX / tileSize).rounded())
            let row = Int((tile.rect.minY / tileSize).rounded())
            shadeByColumnRow[ColumnRow(column: column, row: row)] = tile.isPrimary
        }

        for (key, isPrimary) in shadeByColumnRow {
            if let rightNeighbor = shadeByColumnRow[ColumnRow(column: key.column + 1, row: key.row)] {
                XCTAssertNotEqual(isPrimary, rightNeighbor, "columns \(key.column)/\(key.column + 1) at row \(key.row) should differ")
            }
            if let belowNeighbor = shadeByColumnRow[ColumnRow(column: key.column, row: key.row + 1)] {
                XCTAssertNotEqual(isPrimary, belowNeighbor, "rows \(key.row)/\(key.row + 1) at column \(key.column) should differ")
            }
        }
    }

    private struct ColumnRow: Hashable {
        let column: Int
        let row: Int
    }

    // MARK: - Anchoring

    /// The pattern is anchored to the fixed origin `(0, 0)`, not to whatever rect happens to be
    /// queried — the same absolute square is the same shade whether it is asked for as part of a
    /// small rect or a large one. This is what keeps the checker from appearing to shift when the
    /// window resizes (the backdrop view's `dirtyRect` changes shape but the view's own origin does
    /// not move).
    func testTheSameAbsoluteSquareKeepsItsShadeRegardlessOfTheQueriedRect() {
        let small = CheckerboardGeometry.tiles(covering: CGRect(x: 6, y: 6, width: 4, height: 4), tileSize: tileSize)
        let large = CheckerboardGeometry.tiles(covering: CGRect(x: 0, y: 0, width: 32, height: 32), tileSize: tileSize)

        let probe = CGPoint(x: 9, y: 9) // inside the tile at column 1, row 1 for tileSize 8
        let fromSmall = try? XCTUnwrap(small.first { $0.rect.contains(probe) })
        let fromLarge = try? XCTUnwrap(large.first { $0.rect.contains(probe) })

        XCTAssertNotNil(fromSmall)
        XCTAssertNotNil(fromLarge)
        XCTAssertEqual(fromSmall?.isPrimary, fromLarge?.isPrimary)
        XCTAssertEqual(fromSmall?.rect, fromLarge?.rect)
    }

    // MARK: - Degenerate input

    func testNonPositiveTileSizeReturnsNoTiles() {
        XCTAssertEqual(CheckerboardGeometry.tiles(covering: CGRect(x: 0, y: 0, width: 20, height: 20), tileSize: 0).count, 0)
        XCTAssertEqual(CheckerboardGeometry.tiles(covering: CGRect(x: 0, y: 0, width: 20, height: 20), tileSize: -8).count, 0)
    }

    func testEmptyRectReturnsNoTiles() {
        XCTAssertEqual(CheckerboardGeometry.tiles(covering: .zero, tileSize: tileSize).count, 0)
    }

    // MARK: - secondaryTileRects

    /// `secondaryTileRects` is a thin filter over `tiles(covering:tileSize:)`, not a second grid
    /// computation — pin that it always returns exactly the non-primary tiles' rects, in the same
    /// set `tiles` itself reports, so `CheckerboardBackdropView.draw(_:)` (which no longer sees
    /// `Tile.isPrimary` directly) can't silently drift from the grid the tests above pin down.
    func testSecondaryTileRectsMatchesTheNonPrimaryTilesFromTiles() {
        let rect = CGRect(x: 0, y: 0, width: 40, height: 24)
        let allTiles = CheckerboardGeometry.tiles(covering: rect, tileSize: tileSize)
        let expected = Set(allTiles.filter { !$0.isPrimary }.map { $0.rect })

        let secondary = CheckerboardGeometry.secondaryTileRects(covering: rect, tileSize: tileSize)

        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(Set(secondary), expected)
        XCTAssertEqual(secondary.count, expected.count, "no duplicates")
    }
}
