import XCTest

@testable import ShotSumo

// Same gate as the rest of the paid surface — see the note at the top of `AccessGateTests`.
#if PAID_SURFACE

/// The *stateful* half of the purchase module: what `OriginalPurchase.verdict` reads back out of
/// `UserDefaults`, and what `ProEntitlement.commit` writes into it.
///
/// `AccessGateTests` covers the pure rules; this file covers the storage those rules are read
/// through, because that is where the failures with real consequences live. A verdict that is
/// written to the wrong domain, or read through a probe that cannot tell "false" from "absent",
/// locks out a customer who paid nothing wrong — and unlike a mis-parsed version string, a value on
/// disk outlives the process that made the mistake.
///
/// Nothing here needs StoreKit. Both types keep their persistence deliberately separable from the
/// framework: `verdict` is one `UserDefaults` read, and `commit` takes a `Resolution` that
/// `resolve(from:)` will produce from plain snapshots.
///
/// **This suite writes to the app's real preferences** (hosted target — see `TestSupport`), so
/// every key it touches goes through `DefaultsSnapshot`.
///
/// One thing cannot be put back the same way, and it is what shapes the first test below.
/// `UserDefaults` offers no removal for the registration domain — `removeVolatileDomain(forName:)`
/// is documented as not applying to it, and `register(defaults:)` only ever merges — so the moment
/// any test registers `grandfatheredEarlyInstall`, every later read of it in this process sees a
/// value. "The key is absent" therefore cannot be asserted after that point by anybody, which
/// makes leaving the order to XCTest's alphabetical scheduling a trap rather than a style choice.
/// The whole reading contract is consequently one method, in a deliberate order.
final class OriginalPurchaseTests: XCTestCase {

    // MARK: - Keys

    /// The persisted keys, spelled out rather than read from the production constants (which are
    /// `private`, and would not be reachable through `@testable` anyway).
    ///
    /// Duplicating them is as much the point as the necessity. These strings are a compatibility
    /// contract — `grandfatheredEarlyInstall` is what a pre-2.0 customer's answer is stored under
    /// between launches, and renaming it silently turns every one of them back into `.unresolved`.
    /// A test that took the name from the production constant would follow such a rename instead of
    /// failing on it.
    private let grandfatherKey = "grandfatheredEarlyInstall"
    private let entitlementKey = "proEntitlementActive"
    private let debugForceKey = "debugForceProTier"

    // MARK: - Isolation

    private var defaults = DefaultsSnapshot()

    override func setUp() {
        super.setUp()
        defaults.capture(grandfatherKey)
        defaults.capture(entitlementKey)
        // The DEBUG-only tier override short-circuits `ProEntitlement.isActive`, so a developer who
        // left it set would otherwise turn the mirror assertions below into a coin toss.
        defaults.remove(debugForceKey)
    }

    override func tearDown() {
        // The registration made below is deliberately *not* undone: there is no API that can. It is
        // harmless — `grandfatheredEarlyInstall` is read by nothing else in the suite, and the app
        // under test is short-circuited past the gate anyway (`AccessGate.isBypassedForTesting`) —
        // but it is the reason the reading contract is asserted in one ordered method.
        defaults.restore()
        super.tearDown()
    }

    // MARK: - Reading the verdict

    /// The whole reading contract, in the only order in which it can be asserted.
    ///
    /// Five properties, each of which locks somebody out if it is wrong:
    ///
    /// 1. **Absence is not refusal.** A key that was never written reads `.unresolved` and opens
    ///    the gate, whereas a stored `false` is a determined refusal that closes it.
    ///    `bool(forKey:)` cannot tell those apart, and that conflation is what used to lock the app
    ///    on an install that had simply never resolved.
    /// 2. **Both determined answers round-trip**, so a resolution is worth storing at all.
    /// 3. **A refusal already on disk is dropped before the session answer is registered.** Without
    ///    that, the ordering in property 5 works against the user instead of for them: a `false`
    ///    committed by a pre-fix sandbox or TestFlight run outranks every later session answer and
    ///    can never be dislodged. Only a refusal is dropped — a persisted `true` is a grandfathered
    ///    customer's answer and is exactly what property 5 protects.
    /// 4. **A non-production verdict is visible for the session and absent from disk.** The visible
    ///    half is what keeps sandbox testers and App Review at the paywall (guideline 2.3.1). The
    ///    unwritten half is what stops that answer following the user home: the same Mac can run a
    ///    TestFlight or sandbox build today and a production build tomorrow, and the mirror is
    ///    precisely what tomorrow's launch consults when `AppTransaction.shared` throws. A
    ///    persisted `false` there would be a refusal minted by an environment whose version string
    ///    this app had already decided not to believe, locking a genuine pre-2.0 customer out
    ///    permanently in the one situation the mirror exists to protect them from.
    /// 5. **A persisted answer outranks a session registration.** This is the case the mechanism
    ///    was chosen for, not a bonus: the registration domain is last in the search order, so a
    ///    customer resolved as grandfathered in production does not come out of one sandbox run
    ///    holding a `false`.
    ///
    /// The drop and the registration are performed here rather than by calling
    /// `OriginalPurchase.resolve()`, which needs a signed `AppTransaction` no hosted unit test can
    /// produce, and whose non-production branch is `private` besides. What is under test is the
    /// mechanism that branch uses, in that branch's order, asserted through the reader the app uses.
    func testTheVerdictReadingContract() throws {
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        func persisted() -> Any? {
            UserDefaults.standard.persistentDomain(forName: domain)?[grandfatherKey]
        }

        // 1 & 2 — presence, not just the bool. Must come before anything is registered.
        defaults.remove(grandfatherKey)
        XCTAssertEqual(
            OriginalPurchase.verdict,
            .unresolved,
            "an absent key is a question never answered, not an answer of no"
        )

        defaults.set(grandfatherKey, false)
        XCTAssertEqual(OriginalPurchase.verdict, .notGrandfathered)

        defaults.set(grandfatherKey, true)
        XCTAssertEqual(OriginalPurchase.verdict, .grandfathered)

        // Non-vacuousness for what follows: prove this process's writes *do* reach the persistent
        // domain, so that the absence asserted in step 4 is evidence of something rather than of
        // the reader being blind.
        XCTAssertNotNil(persisted(), "a committed verdict must be visible in the persistent domain")
        defaults.remove(grandfatherKey)
        XCTAssertNil(persisted())

        // 3 — a refusal already on disk is dropped before the session answer is registered, which
        // is the order the non-production branch of `resolve()` follows. It has to: the
        // registration domain is last in the search order, so a `false` left here would outrank
        // every session answer forever, and a pre-fix sandbox run really did commit one.
        defaults.set(grandfatherKey, false)
        XCTAssertEqual(OriginalPurchase.verdict, .notGrandfathered, "fixture: a stored refusal reads as one")
        XCTAssertNotNil(persisted(), "fixture: and it really is on disk before the drop")
        UserDefaults.standard.removeObject(forKey: grandfatherKey)
        XCTAssertNil(persisted(), "the stale refusal must be gone from disk, not merely shadowed")
        XCTAssertEqual(
            OriginalPurchase.verdict,
            .unresolved,
            "with nothing registered yet, dropping it leaves the question open rather than answered"
        )

        // 4 — the session-only verdict, registered on top of the drop just made. From here on the
        // key is permanently present in this process; see the note in `tearDown`.
        UserDefaults.standard.register(defaults: [grandfatherKey: false])
        XCTAssertEqual(
            OriginalPurchase.verdict,
            .notGrandfathered,
            "a sandbox or Xcode run must still be sent to the paywall for the rest of the session"
        )
        XCTAssertNil(
            persisted(),
            "and that answer must not be written to disk, where the next production launch would inherit it"
        )

        // 5 — and a real production answer still wins over it.
        defaults.set(grandfatherKey, true)
        XCTAssertEqual(
            OriginalPurchase.verdict,
            .grandfathered,
            "a production answer on disk must survive a non-production run in the same install"
        )
    }

    // MARK: - Committing an entitlement

    private func resolution(isPro: Bool) -> ProEntitlement.Resolution {
        // `Resolution`'s initialiser is fileprivate on purpose — `resolve(from:)` is the only way to
        // make one, here as in the app.
        let entitling = ProEntitlement.TransactionSnapshot(
            productID: PurchaseConfig.productID,
            expirationDate: nil,
            revocationDate: nil
        )
        return ProEntitlement.resolve(from: isPro ? [entitling] : [])
    }

    /// An empty sweep commits `false` over an active entitlement, and that is a **documented,
    /// accepted decision** rather than a bug this test has overlooked.
    ///
    /// `Transaction.currentEntitlements` is an `AsyncSequence` with no error channel, so a customer
    /// with genuinely nothing and a customer StoreKit could not reach are indistinguishable at this
    /// layer; Apple's own sample code commits the sweep the same way, and Restore Purchases is the
    /// documented way back. The test exists to pin the behaviour so that changing it has to be a
    /// decision, not a side effect — see the type comment on `ProEntitlement`.
    @MainActor
    func testAnEmptySweepCommitsFalseOverAnActiveEntitlement() {
        ProEntitlement.commit(resolution(isPro: true))
        XCTAssertTrue(ProEntitlement.isActive)

        ProEntitlement.commit(resolution(isPro: false))
        XCTAssertFalse(
            ProEntitlement.isActive,
            "an empty sweep is committed as-is — accepted, and Restore Purchases is the way back"
        )
    }

    /// The notification is what redraws Preferences, and it fires on a *change* of value only.
    /// Posting on every commit would repaint on each launch refresh and each renewal; not posting
    /// on a real change would leave the UI claiming a tier the user no longer has.
    @MainActor
    func testTheEntitlementNotificationFiresOnlyWhenTheValueMoves() {
        ProEntitlement.commit(resolution(isPro: false))

        let changed = XCTNSNotificationExpectation(name: .proEntitlementDidChange)
        ProEntitlement.commit(resolution(isPro: true))
        wait(for: [changed], timeout: 1)

        let unchanged = XCTNSNotificationExpectation(name: .proEntitlementDidChange)
        unchanged.isInverted = true
        ProEntitlement.commit(resolution(isPro: true))
        wait(for: [unchanged], timeout: 0.2)
    }
}

#endif
