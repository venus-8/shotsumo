import Foundation
import Observation
import StoreKit
import os

// PAID_SURFACE gate (issue #125): 1.0.0 ships free with no StoreKit surface at all — the running
// app must make no network calls — so this whole file compiles out. See project.yml's
// PAID_SURFACE comment for how 2.0 turns it back on.
#if PAID_SURFACE

/// The app's whole StoreKit surface: load the product, buy it, restore it, and keep
/// `ProEntitlement`'s synchronous mirror in step with what Apple says.
///
/// **Isolation.** The class is `@MainActor` because everything it publishes drives UI. The two
/// pieces that must not be: the `Transaction.updates` listener and the `currentEntitlements` sweep,
/// both `nonisolated async` (such a function does not inherit its caller's actor — the same
/// mechanism `EditorWindowController.runExport` relies on), so consuming those sequences never
/// occupies the main actor. They hop back in only to publish a result.
///
/// **Verification.** Every transaction, from every source — a purchase, a restore, the update
/// stream — goes through `verified(_:)`. `.unverified` is dropped without ever unwrapping its
/// payload, so a transaction whose signature Apple did not accept cannot grant Pro.
@MainActor
@Observable
final class PurchaseManager {

    static let shared = PurchaseManager()

    nonisolated static let log = Logger(subsystem: "app.shotsumo", category: "purchase")

    /// What we know about the subscription product itself.
    enum ProductState {
        case idle
        case loading
        case loaded(Product)
        /// Carries a user-facing sentence; the App Store was unreachable or returned nothing.
        case unavailable(String)
    }

    /// Where the user is in a purchase / restore.
    enum PurchaseState: Equatable {
        case idle
        case purchasing
        case restoring
        /// Ask to Buy / SCA — Apple will deliver the transaction later through `Transaction.updates`.
        case pending
        case purchased
        case failed(String)
    }

    private(set) var productState: ProductState = .idle
    private(set) var purchaseState: PurchaseState = .idle

    /// Mirror of `ProEntitlement.isActive` for SwiftUI to observe. The export path never reads this
    /// one — it reads `ProEntitlement.isActive` directly, synchronously, off the main actor.
    private(set) var isPro: Bool = ProEntitlement.isActive

    /// Whether this Apple ID can still take the 2-week free trial. One introductory offer per
    /// subscription group per Apple ID, ever, so the paywall must not promise a trial to someone
    /// who has already used it.
    private(set) var isEligibleForIntroOffer = false

    /// Held for the app's lifetime and never cancelled — see `start()`.
    private var updatesTask: Task<Void, Never>?

    private var didStart = false

    /// Whether the launch-time resolution has finished, whatever it concluded.
    ///
    /// That resolution covers everything `AccessGate` decides on — the subscription entitlement and
    /// the grandfathering verdict — and nothing else; product metadata is deliberately outside it,
    /// because it is a network round-trip the gate must never wait on.
    ///
    /// Nothing polls this any more (issue #350): the pre-#344 capture gate had a bounded
    /// `AccessGate.waitForInitialResolution()` that watched this flag, deleted along with the rest
    /// of that gate once every check moved to `EditorAccess`'s synchronous, per-feature reads (see
    /// `AccessGate`'s own header). The flag itself is left in place — it still records whether the
    /// launch-time resolution has finished, whatever it concluded — in case a future caller needs
    /// that signal again, but today it has none.
    private(set) var didResolveInitialState = false

    private init() {}

    // MARK: - Lifecycle

    /// Starts the transaction listener and the first entitlement/product load. Called once from
    /// `AppDelegate.applicationDidFinishLaunching`.
    ///
    /// The listener has to be running before anything else, and for as long as the app is: renewals,
    /// revocations (refunds), purchases made on another device and Ask-to-Buy approvals all arrive
    /// through `Transaction.updates` and nowhere else. Dropping it means the entitlement quietly
    /// stops tracking reality.
    func start() {
        guard !didStart else { return }
        didStart = true

        updatesTask = Task { [self] in
            await observeTransactionUpdates()
        }

        // Entitlement and grandfathering first: together they are what `AccessGate` reads, and
        // both resolve from locally stored transactions without needing the network. Product
        // metadata (price strings) is only needed once the user opens the paywall, so it goes
        // second and may well fail.
        let resolution = Task { [self] in
            await refreshEntitlements()
            await OriginalPurchase.resolve()
            didResolveInitialState = true
        }

        Task {
            await resolution.value
            await self.loadProduct()
            // The resolution above ran before the product existed, so `refreshEntitlements()` could
            // not consult the subscription group's status — the fallback that covers an entitlements
            // list which comes back empty for a real subscriber. Re-run it once now that it can, and
            // only when the first pass found nothing — a subscriber already resolved network-free
            // never reaches this line, so the ordinary launch costs exactly what it did before.
            if !self.isPro { await self.refreshEntitlements() }
        }
    }


    /// Consumes `Transaction.updates` for the app's lifetime.
    ///
    /// `nonisolated`: the sequence is consumed off the main actor; only `refreshEntitlements()`
    /// hops back on. The loop ends only when the process does.
    private nonisolated func observeTransactionUpdates() async {
        for await update in StoreKit.Transaction.updates {
            guard let transaction = Self.verified(update) else {
                // Already logged by `verified`. Entitlement is left exactly as it was.
                continue
            }
            // Finishing is what stops StoreKit redelivering this transaction on every launch.
            await transaction.finish()
            await refreshEntitlements()
        }
    }

    // MARK: - Entitlement

    /// Re-resolves the entitlement from `Transaction.currentEntitlements` and commits it to
    /// `ProEntitlement`'s mirror. Safe to call as often as we like; it is the only writer.
    func refreshEntitlements() async {
        var snapshots = await Self.currentEntitlementSnapshots()
        // `Transaction.currentEntitlements` is the network-free primary source and stays that way.
        // It is not, however, always complete: observed 2026-09-04, immediately after a successful
        // trial purchase, it yielded nothing while `Transaction.all` held the transaction and the
        // group's own `status` read `.subscribed`. Resolving from it alone therefore told a
        // subscriber their purchase had not worked. The group status is Apple's authoritative
        // answer for an auto-renewable subscription, so it is consulted — but only as a fallback,
        // and only when the primary source found nothing, so the ordinary path keeps its
        // no-network guarantee.
        if snapshots.isEmpty, let fromStatus = await subscriptionStatusSnapshot() {
            snapshots = [fromStatus]
            Self.log.notice("entitlement from subscription status: id=\(fromStatus.productID, privacy: .public)")
        }
        ProEntitlement.commit(ProEntitlement.resolve(from: snapshots))
        isPro = ProEntitlement.isActive

        // An Ask to Buy / SCA purchase leaves `purchaseState` on `.pending` and returns; the
        // approved transaction arrives minutes or days later through `Transaction.updates`, which
        // lands here. Without this the paywall — if it is still open, which for a child waiting on
        // a parent's approval is exactly when it is — would show "Active" and "Waiting for
        // approval" at the same time, and nothing would ever clear the second one short of
        // reopening the sheet.
        //
        // Deliberately keyed on `isPro` and not on `AccessGate.isUnlocked`: the gate fails open, so
        // an *unverified* user would otherwise be told their pending purchase had gone through when
        // no transaction ever arrived. Only a real entitlement resolves a real purchase. Nothing
        // else is touched — `.purchasing`, `.restoring` and `.failed` all belong to a flow that is
        // still running or has already reported, and a renewal arriving while the paywall sits at
        // `.idle` is not news.
        if purchaseState == .pending, isPro {
            purchaseState = .purchased
        }

        if case .loaded(let product) = productState {
            await refreshIntroOfferEligibility(for: product)
        }
    }

    /// Reads the current entitlements off the main actor and reduces each verified transaction to
    /// the three fields `ProEntitlement.resolve` needs. Unverified entries are skipped, so they
    /// cannot contribute to the decision either way.
    private nonisolated static func currentEntitlementSnapshots() async -> [ProEntitlement.TransactionSnapshot] {
        var snapshots: [ProEntitlement.TransactionSnapshot] = []
        var seen = 0
        var rejected = 0
        var seenIDs: [String] = []
        for await result in StoreKit.Transaction.currentEntitlements {
            seen += 1
            guard let transaction = verified(result) else {
                rejected += 1
                continue
            }
            seenIDs.append(transaction.productID)
            snapshots.append(
                ProEntitlement.TransactionSnapshot(
                    productID: transaction.productID,
                    expirationDate: transaction.expirationDate,
                    revocationDate: transaction.revocationDate
                )
            )
        }
        // An empty entitlement set and a set whose every entry was filtered out look identical from
        // `ProEntitlement.resolve`'s side, and both end as "the purchase went through but Pro isn't
        // active" — the one sentence a paying user must never see without us knowing why.
        log.notice(
            """
            current entitlements: seen=\(seen, privacy: .public) rejected=\(rejected, privacy: .public) \
            kept=\(snapshots.count, privacy: .public) ids=\(seenIDs.joined(separator: ","), privacy: .public) \
            want=\(PurchaseConfig.productID, privacy: .public)
            """
        )
        return snapshots
    }

    // MARK: - Product

    /// Fetches the subscription product so the paywall can show Apple's own localised price string.
    /// Never invents a price: if this fails there is no "$9.99" fallback anywhere in the UI, only the
    /// `unavailable` message and a Try Again control.
    func loadProduct() async {
        if case .loading = productState { return }
        productState = .loading
        do {
            let products = try await Product.products(for: [PurchaseConfig.productID])
            guard let product = products.first(where: { $0.id == PurchaseConfig.productID }) else {
                Self.log.error("App Store returned no product for \(PurchaseConfig.productID, privacy: .public)")
                productState = .unavailable("Subscription details aren’t available right now.")
                return
            }
            // Eligibility first: `PaywallView` derives the Schedule 2 disclosure and the buy
            // button's label from it, so publishing `.loaded` before it is known makes both
            // visibly change under the user a moment after the sheet appears — on the one screen
            // whose wording Apple checks.
            await refreshIntroOfferEligibility(for: product)
            // What the paywall is about to render, in one line. The failure modes above are logged;
            // a *successful* load that quietly carries no offer, or an offer this Apple ID may not
            // take, is indistinguishable from a broken store without this.
            let offer = product.subscription?.introductoryOffer
            let offerDescription = offer.map {
                "\(String(describing: $0.paymentMode))/\($0.periodCount)x\(String(describing: $0.period))"
            } ?? "none"
            Self.log.notice(
                """
                product loaded: id=\(product.id, privacy: .public) \
                price=\(product.displayPrice, privacy: .public) \
                intro=\(offerDescription, privacy: .public) \
                eligible=\(self.isEligibleForIntroOffer, privacy: .public)
                """
            )
            productState = .loaded(product)
        } catch {
            Self.log.error("product load failed: \(String(describing: error), privacy: .public)")
            productState = .unavailable(Self.message(for: error))
        }
    }

    /// The subscription group's own state, reduced to the snapshot `ProEntitlement.resolve` takes.
    ///
    /// Only the three states Apple defines as *having access* produce a snapshot: `.subscribed`,
    /// and the two it built specifically so a paying customer is not cut off mid-payment-problem,
    /// `.inGracePeriod` and `.inBillingRetryPeriod`. `.expired` and `.revoked` deliberately return
    /// `nil` — this fallback can only ever confirm access that Apple already reports, never invent
    /// it, which is what keeps it from becoming a way to hand the app out for free.
    ///
    /// Returns `nil` when the product is not loaded, which is the case at launch: the resolution
    /// `start()` runs first is network-free by design and must stay that way. `start()` re-runs the
    /// entitlement resolution once the product has loaded, so a subscriber whose entitlements list
    /// came back empty still gets in without touching Restore.
    private func subscriptionStatusSnapshot() async -> ProEntitlement.TransactionSnapshot? {
        guard case .loaded(let product) = productState,
              let subscription = product.subscription,
              let statuses = try? await subscription.status
        else { return nil }

        for status in statuses {
            switch status.state {
            case .subscribed, .inGracePeriod, .inBillingRetryPeriod:
                guard let transaction = Self.verified(status.transaction) else { continue }
                return ProEntitlement.TransactionSnapshot(
                    productID: transaction.productID,
                    expirationDate: transaction.expirationDate,
                    revocationDate: transaction.revocationDate
                )
            default:
                continue
            }
        }
        return nil
    }

    private func refreshIntroOfferEligibility(for product: Product) async {
        guard let subscription = product.subscription else {
            isEligibleForIntroOffer = false
            return
        }
        isEligibleForIntroOffer = await subscription.isEligibleForIntroOffer
    }

    // MARK: - Purchase

    func purchase() async {
        guard case .loaded(let product) = productState else { return }
        purchaseState = .purchasing
        do {
            // `purchase(options:)` (main-actor, macOS 12+) attaches Apple's confirmation sheet to the
            // app's key window, which is the paywall itself. The macOS-only
            // `purchase(confirmIn:options:)` would let us name that window explicitly, but it takes a
            // non-`Sendable` `NSWindow` across a nonisolated async boundary; not worth the fight for
            // an app that has exactly one window open at that moment.
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                guard let transaction = Self.verified(verification) else {
                    purchaseState = .failed(
                        "The App Store couldn’t verify that purchase, so Pro hasn’t been unlocked. Try Restore Purchases."
                    )
                    return
                }
                let expiry = transaction.expirationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
                Self.log.notice(
                    """
                    purchased: id=\(transaction.productID, privacy: .public) \
                    expires=\(expiry, privacy: .public) \
                    revoked=\(transaction.revocationDate != nil, privacy: .public)
                    """
                )
                await transaction.finish()
                await refreshEntitlements()
                purchaseState = AccessGate.isUnlocked
                    ? .purchased
                    : .failed("The purchase went through but Pro isn’t active yet. Try Restore Purchases in a moment.")
            case .pending:
                // Ask to Buy or an SCA challenge. The transaction, if approved, arrives via
                // `Transaction.updates`, which is exactly why that listener is app-lifetime.
                purchaseState = .pending
            case .userCancelled:
                purchaseState = .idle
            @unknown default:
                purchaseState = .idle
            }
        } catch {
            Self.log.error("purchase failed: \(String(describing: error), privacy: .public)")
            purchaseState = Self.isUserCancellation(error) ? .idle : .failed(Self.message(for: error))
        }
    }

    /// Restore Purchases — required by guideline 3.1.1, and the only way a subscriber on a second
    /// Mac, or after reinstalling, gets Pro back.
    ///
    /// `AppStore.sync()` is the heavyweight path (it can ask for an App Store password), so it is
    /// only ever run from the user's explicit tap — never automatically at launch, where
    /// `currentEntitlements` already answers.
    func restore() async {
        purchaseState = .restoring
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            // Re-resolve grandfathering as well, and judge the outcome on `AccessGate` rather than
            // on the subscription alone. `AppTransaction.shared` throws when the receipt is missing
            // or the user is signed out of the App Store, and the launch-time resolution runs once
            // — so a pre-2.0 user on a fresh container (a migration, a reinstall, a second Mac)
            // arrives here locked, with nothing to restore *and* nothing to buy. `AppStore.sync()`
            // is exactly what repairs the receipt that makes them free forever; telling them "no
            // subscription was found" while their access sat one line away would be the worst
            // sentence this app could say to someone who had it before it cost anything.
            //
            // Judging on `AccessGate.isUnlocked` also means an *unverified* outcome reports
            // success — "Pro is active" — rather than a failure. Deliberate:
            // the user does have access, because the gate fails open, so a message saying the
            // restore found nothing would be false as well as alarming. Telling an entitled user
            // their restore failed is the exact failure mode this whole design exists to avoid.
            await OriginalPurchase.resolve()
            purchaseState = AccessGate.isUnlocked
                ? .purchased
                : .failed("No active ShotSumo Pro subscription was found for this Apple ID.")
        } catch {
            Self.log.error("restore failed: \(String(describing: error), privacy: .public)")
            purchaseState = Self.isUserCancellation(error) ? .idle : .failed(Self.message(for: error))
        }
    }

    /// Clears a transient failure / success message, so reopening the paywall starts clean.
    func resetPurchaseState() {
        if case .purchasing = purchaseState { return }
        if case .restoring = purchaseState { return }
        purchaseState = .idle
    }

    // MARK: - Verification

    /// The verification gate.
    ///
    /// StoreKit hands transactions back wrapped in `VerificationResult`. Only `.verified` carries one
    /// whose JWS signature StoreKit checked against Apple's key; `.unverified` is dropped here
    /// without its payload ever being read, so a forged or tampered transaction can never reach
    /// `ProEntitlement`. There is no code path that unwraps an unverified transaction.
    private nonisolated static func verified(_ result: VerificationResult<StoreKit.Transaction>) -> StoreKit.Transaction? {
        switch result {
        case .verified(let transaction):
            return transaction
        case .unverified(_, let error):
            log.error("rejected unverified transaction: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Errors

    /// A dismissed App Store sign-in / confirmation sheet throws rather than returning
    /// `.userCancelled`, and "you cancelled" is not an error worth showing back to the user.
    private nonisolated static func isUserCancellation(_ error: Error) -> Bool {
        if let storeKitError = error as? StoreKitError, case .userCancelled = storeKitError { return true }
        return false
    }

    /// A sentence a user can act on. Only the offline case is worth special-casing — it is the one
    /// failure that is both common and entirely the user's to fix.
    private nonisolated static func message(for error: Error) -> String {
        if let storeKitError = error as? StoreKitError, case .networkError = storeKitError {
            return "Couldn’t reach the App Store. Check your connection and try again."
        }
        return error.localizedDescription
    }
}

#endif
