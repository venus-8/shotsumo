import Foundation
import StoreKit
import os

// PAID_SURFACE gate: with the flag off there is no paid tier, so nothing needs grandfathering and
// this whole file compiles out. See project.yml's PAID_SURFACE comment.
#if PAID_SURFACE

/// Whether this install predates the paid release, and therefore keeps the app for free forever
/// (issue #126).
///
/// **The promise being kept.** Everyone who installed a 1.x build downloaded a free app; 2.0 turns
/// ShotSumo into a subscription. Apple enforces nothing here — a free download only entitles the
/// customer to re-download *that* app, not to the features of later versions — so the commitment
/// is ours and it lives in this file. A grandfathered user is unlocked and is never shown the
/// paywall.
///
/// **Where the answer comes from.** `AppTransaction` is the signed transaction for the app install
/// itself, and its `originalAppVersion` is the version the customer first downloaded. It is
/// JWS-verified by StoreKit, so unlike a `UserDefaults` flag it survives a fresh container and
/// travels to a second Mac with the same Apple Account. Two facts about it decide the shape of
/// everything below:
///
/// 1. **On macOS `originalAppVersion` carries `CFBundleShortVersionString`** — the git tag, e.g.
///    `1.1.2` — whereas iOS gets `CFBundleVersion`. Our two values differ wildly (the build number
///    is `git rev-list --count HEAD`, currently in the hundreds), so comparing against the wrong
///    one would grandfather nobody or everybody.
/// 2. **Outside production the value is a placeholder.** An Xcode run with a local StoreKit
///    configuration, and a sandbox tester, both report a stand-in version (`1.0`-shaped) — which
///    reads as "installed before 2.0" and would silently grandfather every sandbox run *and every
///    App Review reviewer*, making the paywall untestable and unreviewable. So the verdict is
///    honoured **only** when the transaction's environment is `.production`; anywhere else this
///    type records `.notGrandfathered` **for that process only, never on disk** (see
///    `registerForSession(_:previously:)`), and the `#if DEBUG` override on `ProEntitlement` is how
///    a developer unlocks the app locally.
///
/// **Three states, not two.** The answer is a `Verdict`, and the third case is the whole point of
/// it: "we could not find out" is a different fact from "no", and the two used to be collapsed
/// into one `false` that locked the user out. Everything below therefore either writes a
/// *determined* answer or deliberately leaves the verdict `.unresolved` — it never manufactures a
/// refusal out of a failure. `AccessGate` opens on `.unresolved`.
///
/// **The accepted cost (owner decision, 2026-09-03).** An install whose `_MASReceipt` is missing or
/// unreadable cannot be resolved at all, lands on `.unresolved`, and is let in. So this is not a
/// piracy defence and is not trying to be one: an entitled user who cannot get in is a guideline
/// 3.1.1 rejection *and* a 1.x customer locked out of an app they already had, and neither of those
/// can be undone — whereas revenue leaked to someone we failed to verify is recoverable by
/// tightening this in a later version. See issue #228.
enum OriginalPurchase {

    nonisolated static let log = Logger(subsystem: "app.shotsumo", category: "purchase")

    /// What we know about this install's original version.
    enum Verdict: String {
        /// The original version's major is below `firstPaidMajorVersion` — free forever.
        case grandfathered
        /// Determined, and the answer is no: this install arrived at or after the paid release.
        case notGrandfathered
        /// We could not find out — the gate opens anyway, see `AccessGate`.
        case unresolved
    }

    /// The first version that is *not* free: an install whose original version is below this major
    /// is grandfathered. A constant rather than a literal in the comparison, because the next paid
    /// major must not move the line — someone who arrived in 2.x bought a subscription and is not
    /// an early user.
    static let firstPaidMajorVersion: UInt = 2

    /// The highest major that is still believed to *be* a major version.
    ///
    /// `AppTransaction.originalAppVersion` is documented as `CFBundleShortVersionString` on macOS,
    /// but it is a string handed to us by a framework, on a machine we do not control, and the same
    /// property means `CFBundleVersion` on iOS — which for this app is `git rev-list --count HEAD`,
    /// already in the hundreds. A value shaped like `"165"` or `"493"` parses perfectly and would
    /// be read as a major far past the paid release: a *determined* `.notGrandfathered`, which is
    /// the single answer in this file that locks someone out. Manufacturing that from a string we
    /// misunderstood is precisely the fail-closed behaviour the rest of the type no longer has, so
    /// a major above this ceiling is treated as unreadable rather than as a very late version.
    ///
    /// 100 sits far above any major ShotSumo will plausibly reach and far below any build number it
    /// could be confused with, so it separates the two without needing to be exact.
    static let maximumPlausibleMajorVersion: UInt = 100

    /// Persisted mirror, read synchronously by `AccessGate`. Deliberately a new key: nothing that
    /// existed before 2.0 may be mistaken for this decision.
    private static let cacheKey = "grandfatheredEarlyInstall"

    // MARK: - Reading (synchronous, never fails)

    /// The verdict as last resolved. One `UserDefaults` read: no `await`, no network, no clock.
    ///
    /// The key's *absence* is what carries `.unresolved`, which is why this reads `object(forKey:)`
    /// before the bool — `bool(forKey:)` cannot tell a stored `false` from nothing stored at all,
    /// and that conflation is the fail-closed bug being removed. Only `commit` and
    /// `registerForSession` ever put a value behind this key, so "absent" means precisely "no
    /// resolution has succeeded — not on disk, and not yet in this process".
    nonisolated static var verdict: Verdict {
        guard UserDefaults.standard.object(forKey: cacheKey) != nil else { return .unresolved }
        return UserDefaults.standard.bool(forKey: cacheKey) ? .grandfathered : .notGrandfathered
    }

    // MARK: - Resolving (pure)

    /// Reads an `originalAppVersion` string and says whether it predates the paid release.
    ///
    /// Only the leading component is looked at, and it must parse as an unsigned integer *and* land
    /// at or below `maximumPlausibleMajorVersion` (the ceiling is inclusive — 100 is a version,
    /// 101 is not). A version whose major is unreadable — empty,
    /// non-numeric, whitespace-padded, negative, or implausibly large — is `.unresolved`, **not**
    /// `.notGrandfathered`: inventing a "no" out of a string we failed to understand is exactly the
    /// fail-closed behaviour this type no longer has, and the caller's job is then to leave the
    /// question open rather than to refuse. `UInt` rather than `Int` is what rejects a leading minus
    /// instead of reading it as a very early version, and the ceiling is what rejects a
    /// build-number-shaped value instead of reading it as a very late one.
    ///
    /// Pure and total — this is what the unit suite exercises, with no StoreKit in the picture.
    static func verdict(forOriginalAppVersion version: String) -> Verdict {
        let major = version.split(separator: ".", maxSplits: 1).first ?? ""
        guard let value = UInt(major), value <= maximumPlausibleMajorVersion else { return .unresolved }
        return value < firstPaidMajorVersion ? .grandfathered : .notGrandfathered
    }

    // MARK: - Resolving (StoreKit)

    /// Reads Apple's signed app transaction and commits the verdict to the mirror.
    ///
    /// Called at launch (`PurchaseManager.start()`) and again from `restore()`. It is safe to call
    /// as often as we like, and that repetition is load-bearing: a transient failure leaves the
    /// verdict `.unresolved` and therefore heals on the next launch, or the moment the user taps
    /// Restore.
    ///
    /// **Which way each outcome errs.** Every branch below either writes a determined answer or
    /// deliberately leaves the question open; none of them writes a refusal it did not establish,
    /// and only one of them writes anything to disk at all — the one other branch that touches the
    /// preferences file only *removes* from it, and only a refusal.
    ///
    /// - Verified, `.production`, readable version → the answer is persisted in both directions, so
    ///   switching to an Apple Account that bought 2.x cannot inherit a stale `true`. This is the
    ///   only branch that *writes* a value to the preferences file.
    /// - Verified, *not* `.production` → `.notGrandfathered`, **for this process only**. Two things
    ///   are true at once here and they pull in opposite directions.
    ///
    ///   The verdict has to be `.notGrandfathered`, and this is the one branch that does not fail
    ///   open. Outside production `originalAppVersion` is a `1.0`-shaped placeholder, so honouring
    ///   it would grandfather every sandbox tester and every App Review reviewer; and an app that
    ///   unlocks itself once it recognises the review environment is precisely what guideline 2.3.1
    ///   forbids. Sandbox and Xcode runs are *meant* to hit the paywall — that is how the purchase
    ///   gets tested and reviewed. A developer unlocks locally through the `#if DEBUG` bypass, which
    ///   does not exist in a shipped binary.
    ///
    ///   But that verdict must not outlive the process that produced it, which is what persisting it
    ///   used to do. One machine can run a sandbox or TestFlight build today and a production build
    ///   tomorrow, and the mirror is exactly what tomorrow's launch falls back on when
    ///   `AppTransaction.shared` throws. A persisted `false` would then be a stored refusal that the
    ///   user never earned, minted by an environment whose version string this file had already
    ///   decided not to believe — and it would lock a genuine pre-2.0 customer out permanently, in
    ///   the one situation ("broken receipt") the fallback exists to protect them from. So it is
    ///   registered rather than committed; see `registerForSession(_:previously:)`. And because the
    ///   registration domain is last in the search order, a refusal *already* on disk — from a
    ///   pre-fix sandbox run, or from production — would outrank it forever, so this branch drops
    ///   one first. Never a persisted `true`: see the comment at the call.
    /// - Verified, production, unreadable version, or an `.unverified` result, or a thrown error →
    ///   the key is left untouched. If no answer was ever stored the verdict stays `.unresolved`
    ///   and the gate opens; if a determined answer was stored earlier it stands, so a
    ///   grandfathered user who launches with a broken receipt or no network keeps working. The app
    ///   transaction is stored locally, so the offline case normally resolves anyway.
    @MainActor
    static func resolve() async {
        let previous = verdict
        do {
            let result = try await AppTransaction.shared
            guard case .verified(let transaction) = result else {
                log.error("app transaction unverified — verdict left as it was")
                return
            }
            guard transaction.environment == .production else {
                // Not a failure: the expected state under Xcode's local StoreKit configuration and
                // for a sandbox tester, where the version is a placeholder. Logged at notice level
                // because it is exactly what someone debugging "why am I seeing the paywall" needs.
                log.notice("""
                    app transaction environment=\(transaction.environment.rawValue, privacy: .public) \
                    — grandfathering only applies in production
                    """)
                // A refusal already on disk has to go *before* the registration, or it wins forever:
                // the registration domain is last in the search order, so a persisted `false` would
                // outrank every session answer and no later run could dislodge it — including the
                // pre-fix sandbox/TestFlight runs that used to `commit` one. Such a value is exactly
                // one of two things, and dropping it is right for both. Either it is a production
                // "arrived in 2.x" answer, which the next production launch re-derives from the app
                // transaction — and if it cannot, `.unresolved` fails open by design (issue #228),
                // so the cost of dropping it is bounded by that same decision. Or it is a stale
                // sandbox artefact, a refusal the user never earned, which must not stand.
                //
                // A persisted `true` is never touched: that is a grandfathered customer's answer,
                // and being outranked by it is the property `registerForSession` was chosen for.
                if previous == .notGrandfathered {
                    UserDefaults.standard.removeObject(forKey: cacheKey)
                }
                registerForSession(.notGrandfathered, previously: previous)
                return
            }

            let version = transaction.originalAppVersion
            let resolved = verdict(forOriginalAppVersion: version)
            guard resolved != .unresolved else {
                log.error("""
                    original app version=\(version, privacy: .public) \
                    has no readable major — verdict left unresolved
                    """)
                return
            }
            log.log("""
                original app version=\(version, privacy: .public) \
                verdict=\(resolved.rawValue, privacy: .public)
                """)
            commit(resolved, previously: previous)
        } catch {
            log.error("app transaction unavailable: \(String(describing: error), privacy: .public)")
        }
    }

    /// Persists a determined verdict to the mirror and tells the UI when it moved.
    ///
    /// The notification is driven by a change of *verdict*, not by the stored bool flipping:
    /// `.unresolved` → `.notGrandfathered` writes `false` over nothing at all, which the old
    /// bool-to-bool comparison could not see, and it is the transition that takes the app from
    /// "open, unverified" to locked — exactly the one Preferences has to redraw for.
    @MainActor
    private static func commit(_ resolved: Verdict, previously previous: Verdict) {
        UserDefaults.standard.set(resolved == .grandfathered, forKey: cacheKey)
        if resolved != previous {
            NotificationCenter.default.post(name: .proEntitlementDidChange, object: nil)
        }
    }

    /// Records a verdict for the lifetime of this process only, and tells the UI when the effective
    /// answer moved.
    ///
    /// `register(defaults:)` writes into `UserDefaults`' registration domain, and two documented
    /// properties of that domain are exactly what this call needs. It is held in memory and is
    /// **never flushed to the preferences file**, so nothing survives the process — which is the
    /// whole point, since the answer being recorded came from an environment we do not trust to
    /// describe this install. And the key becomes *present*, so `verdict`'s `object(forKey:)` probe
    /// stops reading `.unresolved` and starts reading the registered bool, giving the session
    /// precisely the behaviour a `commit` would have given it.
    ///
    /// The registration domain is also **last** in the search order, so a determined answer written
    /// earlier by `commit` still wins: a grandfathered customer who runs one sandbox build does not
    /// lose the `true` that production resolved for them.
    ///
    /// That last property is why the notification is driven by the *effective* verdict read back
    /// afterwards rather than by the value passed in — when a persisted answer outranks the
    /// registration, nothing changed and Preferences has nothing to redraw.
    @MainActor
    private static func registerForSession(_ resolved: Verdict, previously previous: Verdict) {
        UserDefaults.standard.register(defaults: [cacheKey: resolved == .grandfathered])
        if verdict != previous {
            NotificationCenter.default.post(name: .proEntitlementDidChange, object: nil)
        }
    }
}

#endif
