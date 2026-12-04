import Foundation

/// The outbound pages ShotSumo links to, in one place.
///
/// Six of these live on `heaven8.com`. The site uses clean URLs throughout: no `.html` suffix,
/// no trailing slash. `rateOnAppStore` is the exception: it points at Apple's own App Store, not
/// the ShotSumo site (issue #258).
///
/// `support`, `privacyPolicy` and `termsOfUse` are the app-side links only. **App Store Connect's
/// own Support URL / Privacy Policy URL fields are set separately by the owner, in ASC** — this
/// file says nothing about what they currently contain; ASC is the only place to read that.
///
/// Unlike `PurchaseConfig`, this is not behind `PAID_SURFACE`: the free build shows these links
/// too. `PurchaseConfig` reads `privacyPolicy`/`termsOfUse`/`support` from here for 2.0's
/// subscription disclosure.
enum LegalLinks {

    /// Product landing page.
    static let website = URL(string: "https://heaven8.com/shotsumo")!

    /// What's new — release notes derived from `CHANGELOG.md`.
    static let whatsNew = URL(string: "https://heaven8.com/shotsumo/changelog")!

    /// Send feedback — one shared form for every Heaven8 app; the `app` query param scopes it to
    /// ShotSumo. Deliberately not an email address: publishing one invites harvesters, and the
    /// form satisfies the same App Review requirement without that exposure (issue #163).
    static let feedback = URL(string: "https://heaven8.com/feedback?app=shotsumo")!

    /// Support / landing page.
    static let support = URL(string: "https://heaven8.com/shotsumo/support")!

    /// Privacy policy.
    static let privacyPolicy = URL(string: "https://heaven8.com/shotsumo/privacy")!

    /// Terms of use. Apple's Standard EULA is what actually governs the App Store purchase; this
    /// page is our own statement of terms, and 2.0's in-app subscription disclosure needs a link
    /// with somewhere to point.
    static let termsOfUse = URL(string: "https://heaven8.com/shotsumo/terms")!

    /// Deep link straight to the App Store's write-a-review sheet for ShotSumo (issue #258),
    /// built from the app's own numeric Apple ID (`6805872518`).
    ///
    /// Verified against Apple's own documentation: "Requesting App Store reviews"
    /// (<https://developer.apple.com/documentation/storekit/requesting-app-store-reviews>),
    /// section "Manually request a review" — the sample there is exactly
    /// `https://apps.apple.com/app/idYOURAPPSTOREID?action=write-review`, which is what this
    /// substitutes the app's Apple ID into. There is no Apple documentation for a `macappstore://`
    /// form of this link — that scheme shows up only in third-party writeups, never in Apple's own
    /// docs — so it is deliberately not used here (an undocumented scheme is a guess, not a
    /// verified fact). Note a documented gap in the `https://` form itself: Apple DTS has
    /// acknowledged (developer forums thread 768965, Feedback ID FB15866683) that as of macOS
    /// 15.2 the `action=write-review` parameter is silently dropped on Mac — the link opens the
    /// product page rather than the review sheet directly. That is an OS-level bug in Apple's own
    /// documented mechanism, not a reason to substitute an undocumented one.
    static let rateOnAppStore = URL(string: "https://apps.apple.com/app/id6805872518?action=write-review")!
}
