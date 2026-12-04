import AppKit
import XCTest

@testable import ShotSumo

/// The spotlight tool (issue #261), asserted the only way a machine can: what
/// `AnnotationRenderer.render` actually puts into a flattened image. Whether the result *reads* as
/// "the reader's eye goes here" needs a person looking at it — that belongs in a manual visual
/// check, not here.
@MainActor
final class SpotlightAnnotationTests: XCTestCase {
    private static let fixtureWidth = 200
    private static let fixtureHeight = 150

    private var base: CGImage!

    override func setUp() async throws {
        continueAfterFailure = false
        base = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
    }

    override func tearDown() async throws {
        base = nil
    }

    /// The defining behaviour: the region a spotlight is drawn over stays exactly as it was, and
    /// everything outside it gets darker.
    ///
    /// The hole is a full-height vertical strip so every assertion below only has to reason about
    /// X — sidestepping any question about which of a `CGImage`'s two documented-ambiguous-in-
    /// practice Y conventions `pixelColor(of:at:)`'s flip lands on; see that helper's own comment.
    func testHoleIsUnchangedAndOutsideIsDarkened() throws {
        let hole = CGRect(x: 50, y: 0, width: 60, height: CGFloat(Self.fixtureHeight))
        let flat = try XCTUnwrap(flatten(
            base: base, annotations: [SpotlightAnnotation(rect: hole, showsBorder: false)]
        ))

        let insideBase = try XCTUnwrap(pixelColor(of: base, at: CGPoint(x: 80, y: 65)))
        let insideFlat = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: 80, y: 65)))
        XCTAssertEqual(insideFlat, insideBase, "The hole is painted with the base pixel, untouched")

        let outsideBase = try XCTUnwrap(pixelColor(of: base, at: CGPoint(x: 10, y: 65)))
        let outsideFlat = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: 10, y: 65)))
        XCTAssertNotEqual(outsideFlat, outsideBase, "Outside the hole the pixel must actually change")
        // The fixture colour's red channel is already 0 (see `makeFixtureImage`), so only green and
        // blue have room to get darker; red is asserted merely non-increasing.
        XCTAssertLessThanOrEqual(outsideFlat.r, outsideBase.r, "…and change by getting darker, never lighter")
        XCTAssertLessThan(outsideFlat.g, outsideBase.g)
        XCTAssertLessThan(outsideFlat.b, outsideBase.b)
    }

    /// Two overlapping spotlights must not double-dim the background, and the region inside BOTH
    /// holes must come out exactly as bright as a single hole — not flipped back to dimmed.
    ///
    /// This is the property an even-odd clip would get wrong (two crossings look "outside" the
    /// cleared region again) and the reason `AnnotationRenderer` uses one transparency layer with
    /// idempotent `.clear` fills instead — see its doc comment. Both holes are full-height vertical
    /// strips, for the same X-only reasoning as the test above.
    func testTwoOverlappingSpotlightsDoNotDoubleDimOrFlipBack() throws {
        let fullHeight = CGFloat(Self.fixtureHeight)
        let holeA = CGRect(x: 20, y: 0, width: 60, height: fullHeight)
        let holeB = CGRect(x: 50, y: 0, width: 60, height: fullHeight)
        // x = 65 sits inside both rects — the overlap of the two holes.
        let overlapPoint = CGPoint(x: 65, y: 65)
        // x = 10 sits outside both rects — the overlap of the two DIMMED areas.
        let dimmedPoint = CGPoint(x: 10, y: 65)

        let oneSpotlight = try XCTUnwrap(flatten(
            base: base, annotations: [SpotlightAnnotation(rect: holeA, showsBorder: false)]
        ))
        let twoSpotlights = try XCTUnwrap(flatten(base: base, annotations: [
            SpotlightAnnotation(rect: holeA, showsBorder: false),
            SpotlightAnnotation(rect: holeB, showsBorder: false),
        ]))

        let baseOverlap = try XCTUnwrap(pixelColor(of: base, at: overlapPoint))
        let twoOverlap = try XCTUnwrap(pixelColor(of: twoSpotlights, at: overlapPoint))
        XCTAssertEqual(twoOverlap, baseOverlap,
                      "The region inside both holes is exactly as bright as the untouched base")

        let oneDimmed = try XCTUnwrap(pixelColor(of: oneSpotlight, at: dimmedPoint))
        let twoDimmed = try XCTUnwrap(pixelColor(of: twoSpotlights, at: dimmedPoint))
        XCTAssertEqual(oneDimmed, twoDimmed,
                      "A second spotlight must not darken the background a second time")
    }

    /// The dim is a layer UNDER every other annotation (issue #261) — a shape drawn afterward must
    /// come out at its own full colour, not dimmed by the wash beneath it.
    func testShapeDrawnAfterASpotlightIsNotDimmed() throws {
        let hole = CGRect(x: 10, y: 10, width: 30, height: 30) // deliberately not under the shape
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.redCG
        style.lineWidth = Theme.Stroke.thick
        let rect = CGRect(x: 60, y: 60, width: 40, height: 40)

        let flat = try XCTUnwrap(flatten(base: base, annotations: [
            SpotlightAnnotation(rect: hole, showsBorder: false),
            RectangleAnnotation(rect: rect, style: style),
        ]))

        // (rect.minX, 80) sits on the left edge's stroke centerline, well clear of both corners —
        // full stroke coverage, no antialiasing blend to allow for.
        let stroke = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: rect.minX, y: 80)))
        let expected = Theme.Annotation.red
        guard let expectedRGB = expected.usingColorSpace(.sRGB) else {
            return XCTFail("Could not resolve the expected stroke colour")
        }
        let tolerance: CGFloat = 12
        XCTAssertEqual(CGFloat(stroke.r), expectedRGB.redComponent * 255, accuracy: tolerance)
        XCTAssertEqual(CGFloat(stroke.g), expectedRGB.greenComponent * 255, accuracy: tolerance)
        XCTAssertEqual(CGFloat(stroke.b), expectedRGB.blueComponent * 255, accuracy: tolerance)
    }

    // MARK: - Outline (issue #279)

    /// With the outline on, the edge of the region is stroked in the spotlight's own colour and
    /// width — the fix this issue exists for: without one, the cleared region read as nearly
    /// invisible on a busy or already-bright screenshot.
    func testBorderOnPaintsTheEdgeInTheSelectedColorAndWidth() throws {
        let hole = CGRect(x: 50, y: 0, width: 60, height: CGFloat(Self.fixtureHeight))
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.redCG
        style.lineWidth = Theme.Stroke.thick
        let flat = try XCTUnwrap(flatten(
            base: base,
            annotations: [SpotlightAnnotation(rect: hole, style: style, showsBorder: true)]
        ))

        // hole.minX sits on the stroke's centerline — full coverage, no antialiasing blend to
        // allow for, the same reasoning `testShapeDrawnAfterASpotlightIsNotDimmed` above uses for
        // an ordinary shape's own stroke.
        let edge = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: hole.minX, y: 75)))
        let expected = Theme.Annotation.red
        guard let expectedRGB = expected.usingColorSpace(.sRGB) else {
            return XCTFail("Could not resolve the expected outline colour")
        }
        let tolerance: CGFloat = 12
        XCTAssertEqual(CGFloat(edge.r), expectedRGB.redComponent * 255, accuracy: tolerance)
        XCTAssertEqual(CGFloat(edge.g), expectedRGB.greenComponent * 255, accuracy: tolerance)
        XCTAssertEqual(CGFloat(edge.b), expectedRGB.blueComponent * 255, accuracy: tolerance)
    }

    /// With the outline off, the exact same edge pixel comes out as the untouched base pixel —
    /// **byte-identical** to the tool's behaviour before issue #279, not merely close to it.
    func testBorderOffLeavesTheEdgeAtTheUndimmedOriginal() throws {
        let hole = CGRect(x: 50, y: 0, width: 60, height: CGFloat(Self.fixtureHeight))
        let flat = try XCTUnwrap(flatten(
            base: base,
            annotations: [SpotlightAnnotation(rect: hole, showsBorder: false)]
        ))

        let edgeBase = try XCTUnwrap(pixelColor(of: base, at: CGPoint(x: hole.minX, y: 75)))
        let edgeFlat = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: hole.minX, y: 75)))
        XCTAssertEqual(
            edgeFlat, edgeBase,
            "With the outline off, the edge must read exactly as it did before issue #279 — no rim of any kind"
        )
    }

    /// Regression for the exact failure mode issue #279 called out: `AnnotationRenderer
    /// .drawSpotlights` strokes the outline in its OWN loop, run only after `endTransparencyLayer()`
    /// closes. If the outline were instead folded into the same per-spotlight loop that clears each
    /// hole — stroking right after a spotlight's own `.clear`, before the loop moves on to the next
    /// one — a LATER spotlight's `.clear` overlapping the same pixels would erase that stroke,
    /// because everything painted inside one transparency layer is composited onto the context only
    /// once, when the layer closes; a `.clear` fill that runs after the stroke but still inside the
    /// layer removes it just as completely as it removes the dim.
    ///
    /// `bordered`'s outline sits at its right edge (`x = 100`); `overlapping` is a second, borderless
    /// spotlight placed AFTER it in the annotations array whose hole punches across exactly that
    /// edge — the ordering an interleaved per-spotlight loop would get wrong, and the real
    /// implementation (two separate passes) gets right.
    func testOutlineSurvivesTheTransparencyLayerComposite() throws {
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.redCG
        style.lineWidth = Theme.Stroke.medium
        let bordered = CGRect(x: 40, y: 0, width: 60, height: CGFloat(Self.fixtureHeight)) // edges at x=40, x=100
        // Overlaps only the bordered rect's RIGHT edge (x=100), not its left (x=40), so the probe
        // below is unambiguous about which edge is under test.
        let overlapping = CGRect(x: 90, y: 0, width: 70, height: CGFloat(Self.fixtureHeight))

        let flat = try XCTUnwrap(flatten(base: base, annotations: [
            SpotlightAnnotation(rect: bordered, style: style, showsBorder: true),
            SpotlightAnnotation(rect: overlapping, showsBorder: false),
        ]))

        let edge = try XCTUnwrap(pixelColor(of: flat, at: CGPoint(x: bordered.maxX, y: 75)))
        let expected = Theme.Annotation.red
        guard let expectedRGB = expected.usingColorSpace(.sRGB) else {
            return XCTFail("Could not resolve the expected outline colour")
        }
        let tolerance: CGFloat = 12
        XCTAssertEqual(
            CGFloat(edge.r), expectedRGB.redComponent * 255, accuracy: tolerance,
            "The border must survive even though a later spotlight's hole overlaps this exact pixel"
        )
        XCTAssertEqual(CGFloat(edge.g), expectedRGB.greenComponent * 255, accuracy: tolerance)
        XCTAssertEqual(CGFloat(edge.b), expectedRGB.blueComponent * 255, accuracy: tolerance)
    }

    // MARK: - Pixel readback

    /// The pixel at image-pixel-space `point` (bottom-left origin, same space `SpotlightAnnotation`
    /// stores geometry in). `CGImage.cropping(to:)` is documented top-left origin — the same flip
    /// `AnnotationRenderer.drawBlur`'s `topLeftCrop` applies — so the point is translated before
    /// cropping to a single pixel, which sidesteps any question about a redraw context's own memory
    /// layout entirely.
    private func pixelColor(of image: CGImage, at point: CGPoint) -> PixelColor? {
        let topLeft = CGRect(x: point.x, y: CGFloat(image.height) - point.y - 1, width: 1, height: 1)
        guard let cropped = image.cropping(to: topLeft) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        var ok = false
        pixel.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            ok = true
        }
        guard ok else { return nil }
        return PixelColor(r: pixel[0], g: pixel[1], b: pixel[2], a: pixel[3])
    }
}

/// Plain 8-bit RGBA, `Equatable` so a whole pixel can be compared in one assertion.
private struct PixelColor: Equatable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
}
