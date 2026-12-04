import XCTest

@testable import ShotSumo

// The whole paid surface — and therefore everything asserted here — is behind PAID_SURFACE.
// The default build leaves the flag unset (issue #385), so this file compiles to nothing.
// PurchaseSurfaceOffTests fails if a build sets the flag. Do not set it to make these cases run.
#if PAID_SURFACE

/// The two decisions that stand between a user and the app in 2.0: whether an install predates the
/// subscription (`OriginalPurchase`), and how that combines with an active subscription
/// (`AccessGate`). Plus `ProEntitlement`'s own resolution rules, which decide what "active" means.
///
/// All three are exercised through their pure entry points, with no StoreKit and no preferences
/// involved. That is deliberate and not a compromise: the suite runs *inside* a real ShotSumo
/// process (a hosted bundle — see project.yml), which means `AccessGate.isBypassedForTesting` is
/// set and the mirror-backed properties would answer "unlocked" no matter what. The rules are what
/// can be asserted honestly here; the wiring is what a manual purchase check covers.
final class AccessGateTests: XCTestCase {

    // MARK: - Grandfathering (issue #126)

    func testVersionsBeforeTwoPointZeroAreGrandfathered() {
        for version in ["0.8.1", "1.0.0", "1.0.1", "1.1.2", "1.2.0", "1"] {
            XCTAssertEqual(
                OriginalPurchase.verdict(forOriginalAppVersion: version),
                .grandfathered,
                "\(version) shipped free and must keep the app"
            )
        }
    }

    func testTwoPointZeroAndLaterAreNotGrandfathered() {
        for version in ["2.0.0", "2", "2.1.3", "3.0.0", "10.0.0"] {
            XCTAssertEqual(
                OriginalPurchase.verdict(forOriginalAppVersion: version),
                .notGrandfathered,
                "\(version) is a paid release — its users subscribed rather than arrived early"
            )
        }
    }

    /// A version string we cannot read is not a refusal. It used to be — an unparseable major came
    /// back as "not grandfathered", which locked the app on the strength of a string nobody
    /// understood — and that is the fail-closed behaviour the 2026-09-03 decision removed. The
    /// answer is now `.unresolved`, which `AccessGate` opens on.
    func testUnreadableVersionIsUnresolvedRatherThanARefusal() {
        // "-1.0" is why the parse is `UInt` and not `Int`: signed parsing would read it as major
        // -1, which compares below `firstPaidMajorVersion` and would grandfather it outright.
        for version in ["", ".", "v1.0", "one.two", " 1.0", "-1.0"] {
            XCTAssertEqual(
                OriginalPurchase.verdict(forOriginalAppVersion: version),
                .unresolved,
                "\(version) has no readable major, which is a question left open — not a no"
            )
        }
    }

    /// The other end of the same principle, and the one direction the parser used to get wrong:
    /// a major we understand *too readily* is as dangerous as one we cannot read at all.
    ///
    /// `AppTransaction.originalAppVersion` carries `CFBundleShortVersionString` on macOS but
    /// `CFBundleVersion` on iOS, and this app's build number is `git rev-list --count HEAD` —
    /// already in the hundreds. If a build-number-shaped value ever reached here, an unbounded
    /// parse would read `"165"` as major 165 and mint a *determined* `.notGrandfathered`: the one
    /// answer in the whole type that locks a user out, produced from a string nobody understood,
    /// and unfixable afterwards for whoever it hit. `maximumPlausibleMajorVersion` is what makes
    /// that read as "unreadable" instead, and the table below is its whole specification — the
    /// ceiling is inclusive, so 100 is still a version and 101 is not.
    func testTheMajorVersionParseTable() {
        let expected: [(String, OriginalPurchase.Verdict)] = [
            ("1.2.0", .grandfathered),
            ("2", .notGrandfathered),
            ("2.0.0", .notGrandfathered),
            ("100", .notGrandfathered),
            ("101", .unresolved),
            ("165", .unresolved),
            ("493", .unresolved),
            ("", .unresolved),
            ("-1", .unresolved),
            ("abc", .unresolved),
        ]
        for (version, verdict) in expected {
            XCTAssertEqual(
                OriginalPurchase.verdict(forOriginalAppVersion: version),
                verdict,
                "\(version.isEmpty ? "<empty>" : version) must read as \(verdict.rawValue)"
            )
        }
    }

    // MARK: - Composition (issue #204: one gate, three ways it can read)

    func testSubscriptionUnlocks() {
        XCTAssertEqual(
            AccessGate.access(hasSubscription: true, earlyInstall: .notGrandfathered),
            .subscription
        )
    }

    func testEarlyInstallUnlocks() {
        XCTAssertEqual(
            AccessGate.access(hasSubscription: false, earlyInstall: .grandfathered),
            .earlyInstall
        )
    }

    /// Both is a real state — an early user who subscribed anyway — and it must read as a
    /// subscription, since that is what they are being billed for and what they may want to cancel.
    func testSubscriptionWinsOverEarlyInstall() {
        XCTAssertEqual(
            AccessGate.access(hasSubscription: true, earlyInstall: .grandfathered),
            .subscription
        )
    }

    /// A subscriber whose grandfathering verdict never resolved is still a subscriber. Worth its
    /// own row because it is the ordinary state of every 2.0 customer whose receipt is unreadable
    /// on this machine, and reading it as `.unverified` would understate what they are owed.
    func testSubscriptionWinsOverAnUnresolvedVerdict() {
        XCTAssertEqual(
            AccessGate.access(hasSubscription: true, earlyInstall: .unresolved),
            .subscription
        )
    }

    /// The failing-open case: nothing was confirmed, and the app is open anyway. It reads as
    /// `.unverified` rather than as a subscription, so no part of the UI claims a purchase that
    /// was never seen.
    func testAnUnresolvedVerdictOpensTheAppAsUnverified() {
        XCTAssertEqual(
            AccessGate.access(hasSubscription: false, earlyInstall: .unresolved),
            .unverified
        )
    }

    /// The only way to `nil` — and therefore to the paywall — is a *determined* "no" on both
    /// counts. That is the point of the three-state verdict: the price is shown only to someone we
    /// positively know is not entitled.
    func testNeitherLocksTheApp() {
        XCTAssertNil(AccessGate.access(hasSubscription: false, earlyInstall: .notGrandfathered))
    }

    /// An unverified state is *usable* but is not a claim that anyone paid, and both halves matter:
    /// `isUnlocked` is `access != nil`, so `.unverified` unlocks every Pro feature, while the case
    /// itself is what keeps Preferences and the log from reporting a subscription nobody bought.
    ///
    /// Asserted through the pure rule rather than through `AccessGate.isUnlocked`, which in this
    /// process is short-circuited to `.subscription` by the DEBUG bypass (see
    /// `testTheTestHostBypassesTheGate`) — widening that bypass to make the live property
    /// assertable is exactly what guideline 2.3.1 forbids.
    ///
    /// (`AccessGate` used to carry a second, stricter read — `isDefinitelyUnlocked`, false for
    /// `.unverified` — as the synchronous fast path of the capture gate's bounded async wait. Both
    /// went with that gate in issue #350; nothing in the app distinguishes "open" from "known to be
    /// open" any more.)
    func testAnUnverifiedStateIsUsableButIsNotAClaimOfPurchase() {
        let access = AccessGate.access(hasSubscription: false, earlyInstall: .unresolved)
        XCTAssertNotNil(access, "an unverified state is open — isUnlocked must be true of it")
        XCTAssertEqual(access, .unverified, "and it must not read as a subscription or an early install")
    }

    // MARK: - The suite's own way past the gate

    /// The suite runs hosted inside a real ShotSumo process, and that process deliberately never
    /// starts `PurchaseManager` — so nothing would ever resolve an entitlement and the gate would
    /// lock the app out from under every capture-path test. `AppDelegate` sets the DEBUG-only
    /// bypass for exactly that reason.
    ///
    /// Asserting it here is what turns "someone deleted that line" from a baffling wall of
    /// timeouts and paywalls in unrelated tests into one failure that names the cause. The flag
    /// does not exist in a Release build at all, so this can never be a route past the gate in a
    /// shipped binary (guideline 2.3.1).
    func testTheTestHostBypassesTheGate() {
        XCTAssertTrue(
            AccessGate.isBypassedForTesting,
            "AppDelegate must set AccessGate.isBypassedForTesting for the hosted test process"
        )
        XCTAssertTrue(AccessGate.isUnlocked, "the app under test must not be gated")
    }

    // MARK: - What counts as an active entitlement

    private let product = PurchaseConfig.productID
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(
        productID: String? = nil,
        expires: TimeInterval?,
        revoked: TimeInterval? = nil
    ) -> ProEntitlement.TransactionSnapshot {
        ProEntitlement.TransactionSnapshot(
            productID: productID ?? product,
            expirationDate: expires.map { now.addingTimeInterval($0) },
            revocationDate: revoked.map { now.addingTimeInterval($0) }
        )
    }

    func testUnexpiredSubscriptionIsPro() {
        let resolution = ProEntitlement.resolve(from: [snapshot(expires: 3600)])
        XCTAssertTrue(resolution.isPro)
        XCTAssertEqual(resolution.expiresAt, now.addingTimeInterval(3600))
    }

    /// A transaction whose expiry has already passed still entitles, and this is the point of the
    /// rule rather than an oversight. `Transaction.currentEntitlements` does not report lapsed
    /// subscriptions at all, so the only way one reaches here with a past expiry is the **billing
    /// grace period** — Apple retrying a failed payment while the subscriber keeps their access.
    /// Rejecting it would cut off a paying customer, and would let a wrong system clock do the
    /// same.
    func testAPastExpiryStillEntitlesBecauseOfTheBillingGracePeriod() {
        XCTAssertTrue(ProEntitlement.resolve(from: [snapshot(expires: -1)]).isPro)
    }

    /// A refund or a family-sharing removal arrives as a revocation date, and it takes the
    /// entitlement away even though the expiry is still in the future.
    func testRevokedSubscriptionIsNotPro() {
        XCTAssertFalse(
            ProEntitlement.resolve(from: [snapshot(expires: 3600, revoked: -60)]).isPro
        )
    }

    func testAnotherProductNeverUnlocksPro() {
        XCTAssertFalse(
            ProEntitlement.resolve(
                from: [snapshot(productID: "app.shotsumo.something.else", expires: 3600)]
            ).isPro
        )
    }

    func testNoTransactionsIsNotPro() {
        XCTAssertFalse(ProEntitlement.resolve(from: []).isPro)
    }

    /// Renewals stack up as several transactions; the reported expiry is the furthest one out.
    func testLatestExpiryWins() {
        let resolution = ProEntitlement.resolve(
            from: [snapshot(expires: -3600), snapshot(expires: 60), snapshot(expires: 86_400)]
        )
        XCTAssertTrue(resolution.isPro)
        XCTAssertEqual(resolution.expiresAt, now.addingTimeInterval(86_400))
    }

    // MARK: - The freemium split (issue #344): Tool.isPro and EditorAccess

    /// The whole split, pinned as a set rather than three separate assertions: this fails the
    /// moment a new `Tool` case is added without a Pro/free decision having been made for it,
    /// which a case-by-case list of `XCTAssertFalse`/`XCTAssertTrue` calls would silently miss.
    func testProToolsAreExactlyPixelateSpotlightAndStep() {
        let pro: Set<Tool> = [.blur, .spotlight, .step]
        for tool in Tool.allCases {
            XCTAssertEqual(
                tool.isPro, pro.contains(tool),
                "\(tool) must match the freemium split decided in issue #344"
            )
            XCTAssertEqual(
                tool.proFeature != nil, tool.isPro,
                "\(tool)'s proFeature and isPro must agree, or EditorAccess and the toolbar would disagree"
            )
        }
    }

    /// `EditorAccess.isAvailable` is the fail-open gate widened to every Pro feature, not a second,
    /// stricter one: issue #344 said explicitly not to tighten it so that `.unverified` reads as
    /// locked while doing the split, and #350 then deleted the stricter read it was warning
    /// against. Asserted against the pure composition rule, the same way the
    /// `AccessGate.access(hasSubscription:earlyInstall:)` tests above are — the live mirror is
    /// short-circuited to `.subscription` by the DEBUG test-host bypass, so it cannot exercise
    /// `.unverified` or `nil` from here.
    func testEditorAccessIsAvailableFailsOpenForEveryFeature() {
        let openAccess: [AccessGate.Access?] = [.subscription, .earlyInstall, .unverified]
        let allFeatures: [ProFeature] = [.pixelate, .step, .spotlight, .modernImageFormats]
        for access in openAccess {
            for feature in allFeatures {
                XCTAssertTrue(
                    EditorAccess.isAvailable(feature, access: access),
                    "\(feature) must be available while access is \(String(describing: access)) — fail-open is a property under test, not an accident"
                )
            }
        }
        for feature in allFeatures {
            XCTAssertFalse(
                EditorAccess.isAvailable(feature, access: nil),
                "\(feature) must be locked only for a determined \"not entitled\" (access == nil)"
            )
        }
    }

    /// The live seam matches the pure rule in the one state this hosted process can actually put it
    /// in: `AccessGate.isBypassedForTesting` reads as `.subscription` (see
    /// `testTheTestHostBypassesTheGate`), so every feature must read as available through it too.
    func testEditorAccessIsAvailableThroughTheLiveGate() {
        for feature: ProFeature in [.pixelate, .step, .spotlight, .modernImageFormats] {
            XCTAssertTrue(EditorAccess.isAvailable(feature))
        }
    }

    /// `SettingsStore.lastUsedTool` can still hold a Pro tool from a build where it was free, or
    /// from a lapsed subscription (issue #344, step 5) — restoring it must not reopen a tool the
    /// user can no longer use, and must not do so by popping the paywall unprompted.
    func testRestoringALockedToolFallsBackToRectangle() {
        XCTAssertEqual(
            EditorToolbar.resolveRememberedTool(.blur, isLocked: { _ in true }), .rectangle,
            "a locked stored tool must fall back to the historical default"
        )
        XCTAssertEqual(
            EditorToolbar.resolveRememberedTool(.blur, isLocked: { _ in false }), .blur,
            "an unlocked Pro tool must be restored normally"
        )
        XCTAssertEqual(
            EditorToolbar.resolveRememberedTool(.rectangle, isLocked: { _ in true }), .rectangle,
            "a free tool is never locked, whatever the (irrelevant) predicate says"
        )
    }

    // MARK: - The format gate's save-time half (issue #344, step 7)

    /// `Exporter`'s own half of the AVIF/HEIC gate: a requested modern format resolves to itself
    /// only when it is available, and PNG always passes through untouched — it has nothing to
    /// check. `isModernFormatAvailable` is passed explicitly here rather than through
    /// `EditorAccess`'s live answer, for the same reason `AccessGate.access(hasSubscription:earlyInstall:)`
    /// exists: `Exporter` may not import the purchase layer, so this is the shape that keeps the
    /// rule testable without the hosted test-host's `.subscription` bypass making every case read
    /// as "available".
    func testExporterEffectiveFormatFallsBackToPNGWithoutEntitlement() {
        XCTAssertEqual(Exporter.effectiveFormat(.avif, isModernFormatAvailable: false), .png)
        XCTAssertEqual(Exporter.effectiveFormat(.heic, isModernFormatAvailable: false), .png)
        XCTAssertEqual(Exporter.effectiveFormat(.avif, isModernFormatAvailable: true), .avif)
        XCTAssertEqual(Exporter.effectiveFormat(.heic, isModernFormatAvailable: true), .heic)
        XCTAssertEqual(Exporter.effectiveFormat(.png, isModernFormatAvailable: false), .png)
        XCTAssertEqual(Exporter.effectiveFormat(.png, isModernFormatAvailable: true), .png)
    }
}

#endif
