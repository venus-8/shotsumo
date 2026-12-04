import AppKit
import StoreKit
import SwiftUI

// PAID_SURFACE gate (issue #125): 1.0.0 ships free with no paywall UI at all, so this whole file
// compiles out. See project.yml's PAID_SURFACE comment for how 2.0 turns it back on.
#if PAID_SURFACE

/// The ShotSumo Pro sheet: what Pro includes, the subscription terms Apple requires *before* a
/// purchase, and the controls to buy, restore and manage it.
///
/// Deliberately not a marketing splash. It borrows the Preferences window's construction —
/// `Theme` tokens only, system chrome, footnote-sized supporting text, one accent-tinted primary
/// button — because this is a utility, not a funnel.
///
/// Guideline compliance:
/// - **3.1.2(c)**: `termsBox` states price, duration, that the trial is followed by an
///   auto-renewing subscription, and that it renews until cancelled — all shown before the buy
///   button, never behind a disclosure.
/// - **3.1.1**: a labelled **Restore Purchases** control, always present.
/// - The trial line is only shown when StoreKit says this Apple ID is still eligible for the
///   introductory offer, so the sheet never promises a trial that would not be granted.
///
/// Every number comes from StoreKit — `displayPrice`, the subscription period and the intro-offer
/// period — so other storefronts and currencies read correctly. There is no hardcoded "$9.99"
/// anywhere in this file, and no fallback price if the product fails to load.
struct PaywallView: View {

    /// Called when the user closes the sheet. The two presentation sites differ (SwiftUI `.sheet`
    /// in Preferences, an AppKit sheet in the editor), so dismissal is the caller's business.
    let onDismiss: () -> Void

    private let manager = PurchaseManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            header
            featureList
            offerSection
            statusLine
            actionRow
            linkRow
        }
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .task {
            manager.resetPurchaseState()
            // The product is normally already loaded (AppDelegate kicks it off at launch); this
            // covers a launch where the App Store was unreachable and the user has since come back.
            switch manager.productState {
            case .idle, .unavailable:
                await manager.loadProduct()
            case .loading, .loaded:
                break
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            RoundedRectangle(cornerRadius: Theme.Radius.button)
                .fill(Theme.Color.accentSwiftUI)
                .frame(width: 34, height: 34)
                .overlay {
                    Image(systemName: manager.isPro ? "checkmark.seal.fill" : "sparkles")
                        .font(.system(size: Theme.TypeSize.sheetTitle, weight: .semibold))
                        .foregroundStyle(.white)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text("ShotSumo Pro")
                    .font(.system(size: Theme.TypeSize.sheetTitle, weight: .semibold))
                Text(manager.isPro
                     ? "Active — thanks for supporting ShotSumo."
                     : "Pixelate, Spotlight, Step and modern save formats.")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - What Pro includes

    /// Named by feature, not sold as "full access" (issue #344 — the freemium split). ShotSumo is
    /// free to install and use: capture, rectangle/ellipse/arrow/text, undo/redo, colour and stroke
    /// width, ⌘C and a PNG ⌘S never appear here because none of them are what this subscription
    /// buys — see `Tool.isPro` and `SettingsStore.saveFormat` for the line.
    private var featureList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            featureRow(
                "checkerboard.rectangle",
                "Pixelate",
                "Redact a region with a mosaic blur before you share it."
            )
            featureRow(
                "1.circle.fill",
                "Step",
                "Numbered badges for tutorials and bug reports."
            )
            featureRow(
                "rays",
                "Spotlight",
                "Dim everything outside the region you're pointing at."
            )
            featureRow(
                "photo.on.rectangle.angled",
                "AVIF & HEIC",
                "Modern save formats — a fraction of a PNG's size."
            )
        }
    }

    private func featureRow(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.s) {
            Image(systemName: symbol)
                .font(.system(size: Theme.TypeSize.prefLabel, weight: .medium))
                .foregroundStyle(Theme.Color.accentSwiftUI)
                .frame(width: 18, alignment: .center)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: Theme.TypeSize.prefLabel))
                Text(detail)
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Price + terms

    @ViewBuilder
    private var offerSection: some View {
        if manager.isPro {
            infoBox {
                Text("Your subscription renews automatically until cancelled. Manage or cancel it any time in your Apple ID subscription settings.")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            switch manager.productState {
            case .idle, .loading:
                infoBox {
                    HStack(spacing: Theme.Space.s) {
                        ProgressView().controlSize(.small)
                        Text("Loading subscription details…")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                }
            case .unavailable(let message):
                infoBox {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        Text(message)
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Try Again") { Task { await manager.loadProduct() } }
                            .controlSize(.small)
                    }
                }
            case .loaded(let product):
                termsBox(product)
            }
        }
    }

    /// Price headline plus the Schedule 2 disclosure. Shown before the buy button, always.
    private func termsBox(_ product: Product) -> some View {
        infoBox {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(headline(product))
                    .font(.system(size: Theme.TypeSize.prefLabel, weight: .semibold))
                Text(terms(product))
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// e.g. "2 weeks free, then $9.99 / year" — or without the trial half when this Apple ID has
    /// already used the group's one introductory offer.
    private func headline(_ product: Product) -> String {
        let recurring = "\(product.displayPrice) / \(Self.periodPhrase(product.subscription?.subscriptionPeriod))"
        guard let trial = trialPhrase(product) else { return recurring }
        return "\(trial) free, then \(recurring)"
    }

    private func terms(_ product: Product) -> String {
        let price = product.displayPrice
        let period = Self.periodPhrase(product.subscription?.subscriptionPeriod)
        let tail = "The subscription renews automatically unless auto-renew is turned off at least 24 hours before the end of the current period; manage or cancel it any time in your Apple ID subscription settings."
        if let trial = trialPhrase(product) {
            return "ShotSumo Pro is an auto-renewing subscription. Your free trial lasts \(trial); when it ends, \(price) per \(period) is charged to your Apple ID account. \(tail)"
        }
        return "ShotSumo Pro is an auto-renewing subscription. \(price) per \(period) is charged to your Apple ID account at confirmation of purchase. \(tail)"
    }

    /// The introductory free-trial length, or `nil` when there is no free trial or this Apple ID is
    /// no longer eligible for one (one intro offer per subscription group per Apple ID, ever).
    private func trialPhrase(_ product: Product) -> String? {
        guard manager.isEligibleForIntroOffer,
              let offer = product.subscription?.introductoryOffer,
              offer.paymentMode == .freeTrial
        else { return nil }
        return Self.periodPhrase(offer.period, count: offer.periodCount)
    }

    /// "week" / "1 week" / "3 days" — built from StoreKit's own unit and value, never assumed.
    /// `count` is the offer's `periodCount` (how many of those periods the offer covers).
    private static func periodPhrase(_ period: Product.SubscriptionPeriod?, count: Int = 1) -> String {
        guard let period else { return "period" }
        let total = period.value * max(count, 1)
        let unit: String
        switch period.unit {
        case .day: unit = "day"
        case .week: unit = "week"
        case .month: unit = "month"
        case .year: unit = "year"
        @unknown default: unit = "period"
        }
        // A single unit reads better bare in the recurring price ("$9.99 / year"); anything else
        // needs the count and a plural.
        return total == 1 ? unit : "\(total) \(unit)s"
    }

    // MARK: - Status

    @ViewBuilder
    private var statusLine: some View {
        switch manager.purchaseState {
        case .idle, .purchasing, .restoring:
            EmptyView()
        case .pending:
            statusText(
                "Waiting for approval. ShotSumo will unlock Pro as soon as the purchase is approved.",
                symbol: "clock",
                tint: Theme.Color.inkSoftSwiftUI
            )
        case .purchased:
            // Two things set `.purchased`: `PurchaseManager.restore()`, whenever
            // `AccessGate.isUnlocked`, and `refreshEntitlements()` when an approved Ask to Buy
            // transaction finally lands on a `.pending` state. The gate opens for three different
            // reasons, not one. Asserting today's
            // fixed "Pro is active" sentence for all three would claim a purchase a grandfathered
            // user never made, or worse, a purchase an unverified one specifically could not be
            // confirmed. So the sentence, symbol and tint are derived from `AccessGate.access`
            // instead of hard-coded here — the whole point of the three-state gate is that no
            // part of the UI asserts an entitlement it did not itself see.
            switch AccessGate.access {
            case .subscription:
                statusText("Pro is active. Enjoy Pixelate, Spotlight, Step and modern save formats.", symbol: "checkmark.circle.fill", tint: Theme.Color.successSwiftUI)
            case .earlyInstall:
                statusText("You installed ShotSumo before the subscription — Pro is yours, free, for good.", symbol: "checkmark.circle.fill", tint: Theme.Color.successSwiftUI)
            case .unverified:
                statusText("ShotSumo couldn't confirm a purchase with the App Store. Pro is unlocked for now.", symbol: "info.circle", tint: Theme.Color.inkSoftSwiftUI)
            case nil:
                // Unreachable: `purchaseState` only becomes `.purchased` because the gate was
                // open, so `AccessGate.access` cannot be `nil` while this branch runs. Falls back
                // to today's sentence rather than inventing a fourth message for a state that
                // cannot occur.
                statusText("Pro is active. Enjoy Pixelate, Spotlight, Step and modern save formats.", symbol: "checkmark.circle.fill", tint: Theme.Color.successSwiftUI)
            }
        case .failed(let message):
            statusText(message, symbol: "exclamationmark.triangle.fill", tint: Theme.Color.accentSwiftUI)
        }
    }

    private func statusText(_ text: String, symbol: String, tint: SwiftUI.Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.s) {
            Image(systemName: symbol)
                .font(.system(size: Theme.TypeSize.footnote, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: Theme.TypeSize.footnote))
                .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Actions

    private var isBusy: Bool {
        manager.purchaseState == .purchasing || manager.purchaseState == .restoring
    }

    private var actionRow: some View {
        HStack(spacing: Theme.Space.s) {
            Button(manager.isPro ? "Done" : "Not now") { onDismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer(minLength: Theme.Space.s)
            if isBusy {
                ProgressView().controlSize(.small)
            }
            if manager.isPro {
                Button("Manage Subscription") {
                    NSWorkspace.shared.open(PurchaseConfig.manageSubscriptionsURL)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.Color.accentSwiftUI)
            } else {
                Button(buyTitle) { Task { await manager.purchase() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.Color.accentSwiftUI)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isBusy || !canBuy)
            }
        }
    }

    private var canBuy: Bool {
        if case .loaded = manager.productState { return true }
        return false
    }

    private var buyTitle: String {
        guard case .loaded(let product) = manager.productState else { return "Subscribe" }
        return trialPhrase(product) == nil ? "Subscribe" : "Start Free Trial"
    }

    // MARK: - Links

    /// Restore is always here (guideline 3.1.1). The legal links appear only when their URL is set;
    /// while they are unset the sheet says where the terms can be found instead of showing a control
    /// that looks live and does nothing. See `PurchaseConfig`.
    private var linkRow: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.m) {
                Button("Restore Purchases") { Task { await manager.restore() } }
                    .disabled(isBusy)
                if !manager.isPro {
                    Link("Manage Subscription", destination: PurchaseConfig.manageSubscriptionsURL)
                }
                if let url = PurchaseConfig.privacyPolicyURL {
                    Link("Privacy Policy", destination: url)
                }
                if let url = PurchaseConfig.termsOfUseURL {
                    Link("Terms of Use", destination: url)
                }
                Spacer(minLength: 0)
            }
            .buttonStyle(.link)
            .font(.system(size: Theme.TypeSize.footnote))

            if PurchaseConfig.privacyPolicyURL == nil || PurchaseConfig.termsOfUseURL == nil {
                Text("ShotSumo's Privacy Policy and Terms of Use are linked from its App Store listing.")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkFaintSwiftUI)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Shared box chrome

    /// Same tinted, hairline-bordered box the Preferences free-tier banner uses — one visual
    /// language, no new style introduced for the paywall.
    private func infoBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.m)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.button)
                    .fill(Theme.Color.accentSwiftUI.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.button)
                    .strokeBorder(Theme.Color.accentSwiftUI.opacity(0.35), lineWidth: 1)
            )
    }
}

#endif
