import Foundation

// PAID_SURFACE gate (issue #125): 1.0.0 ships free with no purchase surface at all, so there is
// no product to identify. See project.yml's PAID_SURFACE comment for how 2.0 turns it back on.
#if PAID_SURFACE

/// Store identifiers and outbound links, in one place.
///
/// Everything here mirrors the settled commercial terms; the product id and the group name also
/// have to match the App Store Connect record exactly, and the local
/// `Resources/ShotSumo.storekit` test configuration mirrors both.
enum PurchaseConfig {

    /// The one and only in-app purchase: `ShotSumo Pro`, an auto-renewable annual subscription.
    /// There is deliberately no second product, tier or price.
    static let productID = "app.shotsumo.pro.yearly"

    // MARK: - Legal links

    // Resolved as of 2026-08-27 (#135): the pages are live and the URLs live in
    // `Sources/App/LegalLinks.swift`, which is not behind `PAID_SURFACE` because the free build
    // links to them from Preferences too. These three stay `URL?` on purpose — `PaywallView`
    // renders a link only when its URL is non-nil, and that shape is worth keeping for a page that
    // might be retired later.

    /// Privacy Policy — surfaced next to the subscription terms.
    static let privacyPolicyURL: URL? = LegalLinks.privacyPolicy

    /// Terms of Use (EULA). Apple's Standard EULA still governs the purchase itself; this page is
    /// what the "Terms of Use" link in the in-app subscription disclosure points at.
    static let termsOfUseURL: URL? = LegalLinks.termsOfUse

    /// Support / landing page.
    static let supportURL: URL? = LegalLinks.support

    // MARK: - Apple-owned links

    /// Apple's account-level subscription management page — where a subscriber cancels or changes
    /// the plan. Not a TBD: this is Apple's own URL, not a ShotSumo one. (macOS has no
    /// `showManageSubscriptions` equivalent to iOS's sheet, so opening this page is the route.)
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!
}

#endif
