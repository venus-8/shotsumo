import XCTest

@testable import ShotSumo

/// The default build does not compile the purchase surface (issue #385). This fails at
/// runtime if a build sets `PAID_SURFACE`, and checks the four formerly locked features
/// are available when it does not.
final class PurchaseSurfaceOffTests: XCTestCase {
    func testPurchaseSurfaceIsNotCompiledIn() {
        #if PAID_SURFACE
        XCTFail("PAID_SURFACE is set; the default suite must compile the purchase surface out")
        #else
        XCTAssertTrue(EditorAccess.isAvailable(.pixelate))
        XCTAssertTrue(EditorAccess.isAvailable(.step))
        XCTAssertTrue(EditorAccess.isAvailable(.spotlight))
        XCTAssertTrue(EditorAccess.isAvailable(.modernImageFormats))
        #endif
    }
}
