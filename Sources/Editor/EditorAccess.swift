import Foundation

/// A feature the ShotSumo Pro subscription unlocks (issue #344 — the freemium split). Markup —
/// `.rectangle`, `.ellipse`, `.arrow`, `.text`, undo/redo, ⌘C and a PNG ⌘S — is free forever and
/// has nothing to check here; these four are what the subscription actually buys.
enum ProFeature {
    case pixelate
    case step
    case spotlight
    case modernImageFormats
}

/// The **only** seam between the editor and the purchase layer.
///
/// Every other file under `Sources/Editor/` — and every other layer that needs to know whether a
/// Pro feature is unlocked — asks this type instead of importing anything from `Sources/Purchase/`
/// or writing its own `#if PAID_SURFACE`. That is what keeps the rest of the editor buildable, and
/// fully functional with every tool available, when the flag is off: with no purchase surface in
/// the binary at all, there is nothing to decide, so `isAvailable` is unconditionally `true` and
/// `promptToUnlock` is a no-op.
enum EditorAccess {

    /// Posted whenever Pro access may have changed — a purchase, a restore, a renewal or
    /// revocation arriving on `Transaction.updates`, or the grandfathering verdict finally
    /// resolving. `EditorToolbar`/`EditorWindowController` observe this to repaint locked-tool
    /// chrome in every already-open editor window with no relaunch. A plain `Notification.Name`
    /// costs nothing to declare with the flag off, so observers elsewhere never need a
    /// `#if PAID_SURFACE` of their own just to know this exists — only this file needs to know
    /// what feeds it, and with the flag off nothing ever does.
    static let accessDidChangeNotification = Notification.Name("app.shotsumo.editorAccessDidChange")

    /// Whether `feature` may be used right now.
    ///
    /// With `PAID_SURFACE` off there is no purchase surface at all, so every feature is free — see
    /// the type's own comment. With it on, this reads `AccessGate.access`, the **fail-open** mirror:
    /// `.unverified` — "nothing could be confirmed" — counts as unlocked, deliberately. Under
    /// freemium a false unlock costs strictly less than it did under #204's whole-app gate: the
    /// worst case is someone getting Pixelate for free, which was the status quo before this split.
    /// Do not add a stricter read that treats `.unverified` as locked — #228 is where the fail-open
    /// decision itself gets revisited, not here. (`AccessGate` used to carry exactly such a read,
    /// `isDefinitelyUnlocked`, as the fast path of a bounded async wait for the capture gate; both
    /// were deleted with that gate, issue #350.)
    nonisolated static func isAvailable(_ feature: ProFeature) -> Bool {
        #if PAID_SURFACE
        _ = forwarding // arms the notification forwarder below on first touch
        return isAvailable(feature, access: AccessGate.access)
        #else
        return true
        #endif
    }

    /// Opens the paywall for `feature`. A no-op with the flag off, since nothing is ever locked
    /// then. `@MainActor` because `PaywallPresenter` — like every other window-owning type in this
    /// app — is.
    @MainActor
    static func promptToUnlock(_ feature: ProFeature) {
        #if PAID_SURFACE
        PaywallPresenter.present()
        #endif
    }

    #if PAID_SURFACE
    /// The composition rule on its own, lifted out of the live mirror above for the same reason
    /// `AccessGate.access(hasSubscription:earlyInstall:)` is: so it can be
    /// exercised without StoreKit. There is exactly one rule, and it is `AccessGate`'s own — every feature is
    /// available whenever the app itself is (`access != nil`), `.unverified` included. `feature`
    /// itself does not change the answer: 2.0 has one gate, and this split only widens *where* it
    /// is checked, not into several independent gates.
    nonisolated static func isAvailable(_ feature: ProFeature, access: AccessGate.Access?) -> Bool {
        access != nil
    }

    /// Forwards `AccessGate`'s own entitlement-change notification onto
    /// `accessDidChangeNotification`, so editor UI can observe entitlement changes without
    /// importing anything from `Sources/Purchase/` itself. A `static let` initializer runs exactly
    /// once, the first time any member of this enum is touched from a `#if PAID_SURFACE` build —
    /// which `isAvailable(_:)` above always does — so nothing else has to remember to arm it.
    private static let forwarding: Void = {
        NotificationCenter.default.addObserver(
            forName: .proEntitlementDidChange,
            object: nil,
            queue: .main
        ) { _ in
            NotificationCenter.default.post(name: EditorAccess.accessDidChangeNotification, object: nil)
        }
    }()
    #endif
}
