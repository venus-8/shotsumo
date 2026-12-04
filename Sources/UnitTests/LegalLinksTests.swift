import XCTest

@testable import ShotSumo

/// `LegalLinks` is seven `URL(string:)!` force-unwraps — this suite exists to catch a typo'd
/// literal at test time instead of a crash the first time someone clicks a menu item (issue #258).
final class LegalLinksTests: XCTestCase {
    /// Every constant force-unwraps its literal today; this only re-asserts that none of them is
    /// somehow an empty/degenerate URL, since a malformed literal would already have crashed
    /// `LegalLinks` at load time rather than surfacing as a test failure here.
    func testEveryLinkIsANonEmptyURL() {
        let links: [URL] = [
            LegalLinks.website,
            LegalLinks.whatsNew,
            LegalLinks.feedback,
            LegalLinks.support,
            LegalLinks.privacyPolicy,
            LegalLinks.termsOfUse,
            LegalLinks.rateOnAppStore,
        ]
        for link in links {
            XCTAssertFalse(link.absoluteString.isEmpty, "\(link) should not be empty")
        }
    }

    /// The Rate link is built from the app's numeric Apple ID — this pins that settled product
    /// identifier and the documented `action=write-review` query parameter so a future edit that
    /// drops either half fails here instead of silently degrading to a plain product-page link.
    func testRateLinkCarriesTheAppleIDAndWriteReviewAction() {
        let url = LegalLinks.rateOnAppStore.absoluteString
        XCTAssertTrue(url.contains("6805872518"), "Rate link should carry the app's Apple ID: \(url)")
        XCTAssertTrue(url.contains("action=write-review"), "Rate link should request the review sheet: \(url)")
    }
}
