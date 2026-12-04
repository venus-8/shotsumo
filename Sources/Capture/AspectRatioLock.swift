import CoreGraphics
import Foundation

// MARK: - The ratio itself

/// An aspect ratio the region selection can be held to while it is dragged (issue #263).
///
/// **Points, never pixels.** Every function here works in the overlay view's own point space —
/// the same space `CaptureGeometry.cropRect(forSelectionInScreenPoints:on:)` consumes. The pixel
/// crop is still derived from the display mode afterwards, exactly as it is for a free selection.
/// Constraining the *pixel* rect instead would look equivalent and is not: `integralPixelRect`
/// rounds outward to whole pixels, so a 16:9 pixel rect on a fractional-scale display drifts off
/// its ratio by up to a pixel in each axis, and the number in the badge would then disagree with
/// the ratio the user asked for.
///
/// Deliberately free of AppKit — no view, no event, no window — so the arithmetic can be exercised
/// headlessly. `SelectionOverlayView` calls into it; nothing here calls back out. Same shape as
/// `EditorIdleTimeoutPolicy`: a pure value with its own unit-test file.
enum AspectRatioLock: Equatable, Sendable {
    case square
    case landscape4x3
    case landscape3x2
    case landscape16x9
    case portrait3x4
    case portrait2x3
    case portrait9x16
    /// A ratio frozen from a selection the user had already made ("Current Ratio" in the menu).
    ///
    /// Stores the **ratio**, not the rect it came from: the rect is a rectangle on one display at
    /// one moment, while the ratio is the only part of it that still means anything on the next
    /// drag, possibly on another display at another scale.
    case custom(widthOverHeight: CGFloat)

    // MARK: Menu vocabulary

    /// Landscape group — the first separated block of the menu, after `1:1`.
    static let landscapePresets: [AspectRatioLock] = [.landscape4x3, .landscape3x2, .landscape16x9]
    /// Portrait group — the inverses of `landscapePresets`, in the same order.
    static let portraitPresets: [AspectRatioLock] = [.portrait3x4, .portrait2x3, .portrait9x16]

    /// Width ÷ height. Always finite and > 0 for the presets; a `.custom` built through
    /// `frozen(from:)` is guaranteed the same, and one built by hand is checked at every use.
    var widthOverHeight: CGFloat {
        switch self {
        case .square: 1
        case .landscape4x3: 4.0 / 3.0
        case .landscape3x2: 3.0 / 2.0
        case .landscape16x9: 16.0 / 9.0
        case .portrait3x4: 3.0 / 4.0
        case .portrait2x3: 2.0 / 3.0
        case .portrait9x16: 9.0 / 16.0
        case .custom(let ratio): ratio
        }
    }

    /// The menu item's title. `.custom` is "Current Ratio" because that is the item it checks —
    /// there is no separate row for a frozen ratio, it takes over the one that created it.
    var title: String {
        switch self {
        case .square: "1:1"
        case .landscape4x3: "4:3"
        case .landscape3x2: "3:2"
        case .landscape16x9: "16:9"
        case .portrait3x4: "3:4"
        case .portrait2x3: "2:3"
        case .portrait9x16: "9:16"
        case .custom: "Current Ratio"
        }
    }

    /// Short label for the badge's idle state — what the lock is holding right now.
    ///
    /// A frozen ratio reads as its **number** (`1.60:1`), not as "Custom". The word was the
    /// original choice on the grounds that a number is noise at 13pt, and it was wrong for the
    /// only question the badge is asked: "what am I locked to?" — which "Custom" answers with
    /// "something". Two decimals is the compromise: `1.7778:1` really is noise, `1.78:1` is not,
    /// and it is the same string the menu's `Current Ratio` row prints, so the badge and the menu
    /// can never name one ratio two ways.
    var badgeLabel: String {
        switch self {
        case .custom: numericLabel
        default: title
        }
    }

    /// The ratio as a number against a height of 1, to two decimals — `1.60:1`.
    ///
    /// Shared by `badgeLabel` above and by the overlay's `Current Ratio` menu row, which is the
    /// point: the two surfaces name the same frozen ratio with the same string. A ratio no drag
    /// could ever satisfy (a `.custom` built by hand out of a zero, a negative or a NaN —
    /// `frozen(from:)` cannot produce one) has no honest number to print and falls back to the old
    /// word rather than printing `nan:1`.
    var numericLabel: String {
        let ratio = widthOverHeight
        guard ratio.isFinite, ratio > 0 else { return "Custom" }
        return String(format: "%.2f:1", ratio)
    }

    /// The ratio "Current Ratio" freezes out of `rect`, or `nil` when `rect` has no ratio to
    /// freeze — a zero-width or zero-height selection, or a non-finite one. Returning `nil` is
    /// what lets the caller disable the menu item rather than lock the selection to a ratio of
    /// zero, which no drag could ever satisfy.
    static func frozen(from rect: CGRect) -> AspectRatioLock? {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return nil }
        return .custom(widthOverHeight: rect.width / rect.height)
    }

    // MARK: The constraint

    /// The selection a drag from `anchor` to `moving` produces while this ratio holds, clamped so
    /// it stays inside `bounds`.
    ///
    /// `anchor` is the corner that does **not** move. That is the drag's origin for an initial
    /// marquee and the *opposite* corner for a resize handle, which is why one function serves
    /// both: all four handles differ only in which corner is passed as `anchor`.
    ///
    /// **Grow to enclose, then shrink to fit.** Of the two rectangles with this ratio that the
    /// drag could mean — one sized from the horizontal travel, one from the vertical — the larger
    /// is chosen, so the selection always covers everything the pointer swept over. That matches
    /// what the rest of the pipeline promises: `CaptureGeometry.integralPixelRect` also rounds
    /// *outward* rather than nearest, so nothing the user dragged across is silently dropped. The
    /// result is then scaled down about `anchor`, ratio intact, until it fits `bounds` — clamping
    /// the pointer first (which is what a free selection does) would bend the ratio instead.
    ///
    /// A zero-length drag returns an empty rect at `anchor` rather than a minimum-size rectangle:
    /// "the user has not dragged anywhere yet" is the caller's `minimumDragDistance` decision to
    /// make, not this type's.
    func constrainedRect(from anchor: CGPoint, to moving: CGPoint, within bounds: CGRect) -> CGRect {
        let ratio = widthOverHeight
        let anchor = Self.clamp(anchor, to: bounds)

        guard ratio.isFinite, ratio > 0,
              moving.x.isFinite, moving.y.isFinite,
              anchor.x.isFinite, anchor.y.isFinite
        else {
            // Nothing usable to constrain with — behave like a free selection rather than
            // returning a rect nobody can reason about.
            return Self.freeRect(from: anchor, to: Self.clamp(moving, to: bounds))
        }

        let dx = moving.x - anchor.x
        let dy = moving.y - anchor.y
        // A drag with no travel on one axis has no direction on it either; growing towards
        // positive is the arbitrary-but-stable choice, and it is invisible in practice because
        // the other axis is what the user is actually moving.
        let goesRight = dx >= 0
        let goesUp = dy >= 0

        var width = max(abs(dx), abs(dy) * ratio)
        var height = width / ratio

        if bounds.width > 0, bounds.height > 0, width > 0, height > 0 {
            let availableWidth = max(0, goesRight ? bounds.maxX - anchor.x : anchor.x - bounds.minX)
            let availableHeight = max(0, goesUp ? bounds.maxY - anchor.y : anchor.y - bounds.minY)
            let fit = min(1, availableWidth / width, availableHeight / height)
            width *= fit
            height *= fit
        }

        return CGRect(
            x: goesRight ? anchor.x : anchor.x - width,
            y: goesUp ? anchor.y : anchor.y - height,
            width: width,
            height: height
        )
    }

    /// The rectangle `rect` becomes when this ratio is engaged on a selection that **already
    /// exists**, clamped so it stays inside `bounds`.
    ///
    /// Two-phase selection (issue #322) is what makes this a real moment: the rectangle now sits
    /// on screen with the mouse button up, so a ratio picked from the badge's padlock menu has
    /// something in front of the user to reshape. Before that the lock could only ever affect the
    /// *next* drag, which is exactly the complaint — "draw roughly, then pick 4:3 and watch it
    /// snap" is the gesture, and a round trip through the editor is not.
    ///
    /// **The top-left corner is the anchor**, chosen by the owner: the rectangle's top edge and
    /// left edge stay put and the reshape runs rightwards and downwards. Remember this space is
    /// unflipped — y grows upward, so top-left is `(minX, maxY)` and the opposite corner it grows
    /// towards is `(maxX, minY)`.
    ///
    /// Everything else is `constrainedRect(from:to:within:)`'s established behaviour, deliberately
    /// reused rather than restated: grow to enclose (so the reshaped rectangle always covers the
    /// one the user drew — nothing they framed is silently dropped), then shrink about the anchor
    /// to fit the display.
    ///
    /// A selection with no area, or one arrived at through non-finite arithmetic, comes back
    /// **unchanged**. There is no ratio to impose on a rectangle that is not there, and returning
    /// the input is the one answer that cannot make the pending selection worse than it was.
    func applied(to rect: CGRect, within bounds: CGRect) -> CGRect {
        guard rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0
        else { return rect }
        return constrainedRect(
            from: CGPoint(x: rect.minX, y: rect.maxY),
            to: CGPoint(x: rect.maxX, y: rect.minY),
            within: bounds
        )
    }

    /// The unconstrained rect a drag spans — `CaptureGeometry.rect(from:to:)`'s rule, restated
    /// here so this file stays independent of the coordinate-conversion type it sits next to.
    private static func freeRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return point }
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }
}

// MARK: - Session store

/// The ratio the selection overlay is currently locked to, **for one capture** (issue #263).
///
/// In memory on purpose, never `SettingsStore`/`UserDefaults` — the same call `LastRegionStore`
/// makes, for a related reason. A remembered *ratio* cannot go stale the way a remembered *rect*
/// can, but it can still surprise: a lock set for a run of 16:9 slides would silently constrain an
/// unrelated drag afterwards, and the user has no reason to connect the two.
///
/// That surprise arrived: a 4:3 chosen once read as hard-coded on the next, unrelated screenshot.
/// So the lifetime is now one *capture*, not one session —
/// `SelectionOverlayController.run()` clears this at the start of every region capture unless
/// `SettingsStore.rememberAspectRatio` says otherwise. The store itself stays exactly as dumb as
/// it was: it holds a ratio and knows nothing about when it is cleared, which is what keeps the
/// policy in one readable place instead of spread across a store and a preference.
///
/// A singleton, matching `LastRegionStore`, `AppController` and `ActivationPolicy` — the capture
/// surface's other pieces of app-lifetime state. `init()` is not private, so a test can exercise
/// an instance of its own without touching the running app's.
@MainActor
final class AspectRatioLockStore {
    static let shared = AspectRatioLockStore()

    /// The active ratio, or `nil` when the selection is free.
    private(set) var lock: AspectRatioLock?

    init() {}

    /// Sets the active ratio, or clears it when `lock` is `nil`.
    func set(_ lock: AspectRatioLock?) {
        self.lock = lock
    }

    /// Picking the ratio that is already active turns the lock off, the way a checkmark menu
    /// behaves everywhere else on macOS. It is no longer the *only* way back to a free selection —
    /// the menu now carries an explicit `Free` row, because un-checking the active item is a
    /// gesture a menu of ratios gives nobody a reason to try — but it stays, since removing it
    /// would make the checkmark decorative.
    func toggle(_ candidate: AspectRatioLock) {
        set(lock == candidate ? nil : candidate)
    }
}
