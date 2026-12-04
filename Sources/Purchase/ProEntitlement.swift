import Foundation
import os

// PAID_SURFACE gate (issue #125): 1.0.0 ships free, so there is no entitlement to resolve — this
// whole file compiles out. See project.yml's PAID_SURFACE comment for how 2.0 turns it back on.
#if PAID_SURFACE

extension Notification.Name {
    /// Posted on the main thread when the cached Pro entitlement changes value (and only then).
    /// Observers: Preferences and, whenever a future Pro-gated feature needs to react live, the
    /// editor.
    static let proEntitlementDidChange = Notification.Name("app.shotsumo.proEntitlementDidChange")
}

/// The synchronous face of the Pro entitlement.
///
/// **Why a mirror exists at all.** StoreKit is the source of truth and every StoreKit call is
/// `async`. A Pro-gated code path is not guaranteed to be: a background export, or any other work
/// running off the main actor, cannot `await` a StoreKit round-trip without stalling or failing
/// whenever the App Store is unreachable — a screenshot utility that cannot save a screenshot
/// while offline is broken.
///
/// So the entitlement is derived state with a synchronous local mirror. `PurchaseManager` resolves
/// it from `Transaction.currentEntitlements` plus the app-lifetime `Transaction.updates` listener
/// and commits the answer here; every reader goes through `isActive`, which is one `UserDefaults`
/// bool read and cannot fail or block.
///
/// **Which way a stale cache errs: towards the paying customer.** The cache is only ever written
/// from a `Resolution`, i.e. from verified StoreKit transactions, so neither direction can be
/// invented by a caller. What is left is the window where StoreKit has not answered yet (launch,
/// offline, App Store outage) — there the last committed answer simply stands:
///
/// - cache says **Pro**, StoreKit not consulted yet → treated as Pro, so a subscriber keeps their
///   benefit while the app is still talking to Apple, or cannot. The cost is that a subscription
///   which lapsed while the app was closed can look like Pro for a launch or two before the launch
///   refresh lands — an acceptable price, and self-correcting within a second of launch.
/// - cache says **free** → treated as free, and is *never* upgraded optimistically. A first launch,
///   a fresh container or a wiped preference starts free and stays free until a verified transaction
///   says otherwise, so nothing can hand out Pro by guessing.
///
/// **That bias has a blind spot, and it is bounded by time.** The first bullet holds only until the
/// first refresh of the session: `commit(_:)` then writes whatever
/// `Transaction.currentEntitlements` swept up, unconditionally, and that `AsyncSequence` carries no
/// error channel — so a customer with genuinely nothing and a
/// customer StoreKit simply could not reach both commit `false`, indistinguishably. This is accepted
/// rather than fixed (StoreKit 2 offers no way to tell the two apart, and Apple's own sample code
/// commits the sweep the same way); Restore Purchases is the documented way out of it.
///
/// The cache deliberately does **not** expire itself against a stored expiry date. Doing so would
/// let a wrong system clock take a benefit away from a paying customer, which is exactly the
/// failure this bias is designed to avoid. Expiry is StoreKit's job throughout: it decides which
/// transactions get reported as current entitlements at all, a billing grace period included —
/// see `resolve(from:)`.
enum ProEntitlement {

    nonisolated static let log = Logger(subsystem: "app.shotsumo", category: "purchase")

    /// The mirror. Persisted so the answer survives a relaunch and is already correct before the
    /// first StoreKit round-trip completes.
    ///
    /// Note the pre-P3 `"isPro"` key is *not* reused: it was a freely writable debug flag, and a
    /// value left over from testing must not be mistaken for an entitlement. That key is simply
    /// never read again (same treatment as the pre-sandbox `"outputFolderPath"`).
    private static let cacheKey = "proEntitlementActive"

    // MARK: - Reading (synchronous, never fails)

    /// Whether Pro is unlocked, right now, with no `await` and no I/O beyond a `UserDefaults` read.
    /// `AccessGate` is the only consumer: it folds this together with `OriginalPurchase.verdict`
    /// into the one open/closed answer the rest of the app reads.
    nonisolated static var isActive: Bool {
        #if DEBUG
        if let forced = debugForcedTier {
            return forced
        }
        #endif
        return UserDefaults.standard.bool(forKey: cacheKey)
    }

    // MARK: - Resolving (pure)

    /// The fields of a StoreKit `Transaction` that decide entitlement. Lifted into a plain value so
    /// `resolve(from:)` stays pure and reviewable without a StoreKit sandbox: no framework
    /// types, no clock of its own, no side effects.
    struct TransactionSnapshot: Sendable, Equatable {
        let productID: String
        let expirationDate: Date?
        let revocationDate: Date?

        init(productID: String, expirationDate: Date?, revocationDate: Date?) {
            self.productID = productID
            self.expirationDate = expirationDate
            self.revocationDate = revocationDate
        }
    }

    /// A resolved entitlement.
    ///
    /// Its initialiser is `fileprivate`, and `resolve(from:)` — in this file — is the only thing
    /// that can produce one. `commit(_:)` takes a `Resolution` rather than a `Bool`, so an ordinary
    /// caller cannot assign the tier at all: to change it you must first have verified StoreKit
    /// transactions to resolve. That replaces the old freely writable `SettingsStore.isPro` setter.
    struct Resolution: Sendable, Equatable {
        let isPro: Bool
        /// Latest expiry among the entitling transactions. Logged, and nothing else — see the type
        /// comment on why the mirror does not expire itself.
        let expiresAt: Date?

        fileprivate init(isPro: Bool, expiresAt: Date?) {
            self.isPro = isPro
            self.expiresAt = expiresAt
        }
    }

    /// Decides the tier from the transactions StoreKit currently reports as entitlements.
    ///
    /// A snapshot entitles Pro when both hold:
    /// 1. it is for `PurchaseConfig.productID` (an unrelated product never unlocks anything);
    /// 2. it has not been revoked (`revocationDate == nil`) — refunds and family-sharing removals
    ///    arrive this way.
    ///
    /// **The expiry date is deliberately not consulted.** It is tempting to also require
    /// `expirationDate` to be in the future; that is wrong twice over.
    /// `Transaction.currentEntitlements` — the only thing that feeds this function — already
    /// leaves out subscriptions that have actually lapsed, so the check is a no-op in the ordinary
    /// case. Where it is *not* a no-op is the **billing grace period**: while Apple retries a
    /// failed payment (28 days, configured on the App Store Connect product), the subscriber keeps
    /// their access and StoreKit keeps reporting the entitlement even though the last
    /// transaction's expiry has passed. Filtering on expiry would take the app away from a paying
    /// customer in exactly the case Apple built the grace period to protect, and would hand a
    /// wrong system clock the power to do the same — the failure this type's whole bias exists to
    /// avoid.
    ///
    /// Pure: same inputs, same output, no globals read, no clock consulted.
    static func resolve(from snapshots: [TransactionSnapshot]) -> Resolution {
        let entitling = snapshots.filter { snapshot in
            guard snapshot.productID == PurchaseConfig.productID else { return false }
            return snapshot.revocationDate == nil
        }
        return Resolution(
            isPro: !entitling.isEmpty,
            expiresAt: entitling.compactMap(\.expirationDate).max()
        )
    }

    // MARK: - Writing (main actor, `Resolution`-gated)

    /// Stores a resolved entitlement in the mirror and, if the value actually changed, posts
    /// `proEntitlementDidChange`.
    ///
    /// `@MainActor` for one reason: the notification drives UI (canvas repaint, badge visibility,
    /// Preferences rows), so it must be posted on the main thread. The *read* side (`isActive`) is
    /// deliberately unisolated — that is the whole point of the mirror.
    @MainActor
    static func commit(_ resolution: Resolution) {
        let previous = UserDefaults.standard.bool(forKey: cacheKey)
        UserDefaults.standard.set(resolution.isPro, forKey: cacheKey)

        let expiry = resolution.expiresAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
        log.log("entitlement resolved: pro=\(resolution.isPro, privacy: .public) expires=\(expiry, privacy: .public)")

        guard previous != resolution.isPro else { return }
        NotificationCenter.default.post(name: .proEntitlementDidChange, object: nil)
    }

    // MARK: - Debug override

    #if DEBUG
    /// **Debug builds only** — compiled out of Release entirely, so it cannot ship. Lets the tier be
    /// forced during development without a StoreKit transaction, which is what the old writable
    /// `SettingsStore.isPro` flag was really used for.
    ///
    /// The app is sandboxed, so its preferences live in the container, not `~/Library/Preferences`:
    ///
    /// ```sh
    /// P=~/Library/Containers/app.shotsumo/Data/Library/Preferences/app.shotsumo.plist
    /// defaults write "$P" debugForceProTier pro    # force Pro
    /// defaults write "$P" debugForceProTier free   # force Free
    /// defaults delete "$P" debugForceProTier       # back to the real entitlement
    /// ```
    ///
    /// Any other value (or none) means "no override" — read the real mirror.
    private static let debugForceKey = "debugForceProTier"

    private nonisolated static var debugForcedTier: Bool? {
        switch UserDefaults.standard.string(forKey: debugForceKey)?.lowercased() {
        case "pro": return true
        case "free": return false
        default: return nil
        }
    }
    #endif
}

#endif
