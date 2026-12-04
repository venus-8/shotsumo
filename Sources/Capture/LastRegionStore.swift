import AppKit
import CoreGraphics
import Foundation

/// The region the user selected most recently, so the same rectangle can be shot again without
/// dragging it out a second time (issue #199).
///
/// **What is remembered, and in which space.** The display id plus the selection rect in
/// **points local to that display** — the same value `SelectionOutcome.region` carries and the
/// same space `CaptureGeometry.cropRect(forSelectionInScreenPoints:on:)` consumes (origin at the
/// display's own bottom-left, y up; see the three-spaces header in `CaptureGeometry.swift`). No
/// fourth space is introduced, and deliberately **no pixel rect is cached**: pixels only mean
/// something relative to a display mode, so a re-capture re-derives the crop from the mode that is
/// current at the moment it runs. Change the resolution between two shots and the second one still
/// covers the same physical part of the screen.
struct LastRegion: Sendable, Equatable {
    /// The display the selection was made on.
    let displayID: CGDirectDisplayID
    /// The selection, in points local to that display (origin bottom-left, y up).
    let selectionInScreenPoints: CGRect

    /// The part of `selectionInScreenPoints` that still lands on a display of `size` points, or
    /// `nil` when nothing usable is left.
    ///
    /// Clamping rather than failing is the deliberate choice for a rect that merely *overhangs*
    /// the current bounds — a display that came back a little shorter should still re-capture the
    /// part of the region that exists, since the alternative is a feature that silently stops
    /// working after a resolution change. A selection with nothing at all inside the new bounds is
    /// a different case and returns `nil`; so does a sub-point sliver, which would round to an
    /// empty crop further down the pipeline anyway.
    nonisolated func clampedSelection(toScreenSize size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let clamped = selectionInScreenPoints
            .intersection(CGRect(origin: .zero, size: size))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return clamped
    }

    /// Whether this region can still be re-captured against `screens`.
    ///
    /// Two ways it cannot. The display may be **gone** — unplugged, or asleep and dropped from the
    /// list — in which case there is nothing to re-shoot and the feature reports itself
    /// unavailable rather than guessing at a substitute display. Or the display may still be there
    /// but have changed shape so much that the remembered rect no longer overlaps it at all, which
    /// `clampedSelection(toScreenSize:)` decides.
    nonisolated func isUsable(on screens: [ScreenGeometry]) -> Bool {
        guard let screen = screens.first(where: { $0.displayID == displayID }) else { return false }
        return clampedSelection(toScreenSize: screen.frame.size) != nil
    }
}

/// Holds the last region capture's rectangle **for the session only**.
///
/// In memory on purpose, never `SettingsStore`/`UserDefaults`. A saved rect outlives the display
/// layout that gave it meaning: the monitor it was on may not be attached at the next launch, or
/// may have moved, and a re-capture of a region that no longer exists is worse than no feature at
/// all. Quitting ShotSumo forgets it.
///
/// A singleton, matching `AppController`, `ActivationPolicy` and `EditorCommandState` — the
/// capture surface's other pieces of app-lifetime state. `init()` is not private, so a test can
/// exercise an instance of its own without touching the running app's.
@MainActor
final class LastRegionStore {
    static let shared = LastRegionStore()

    /// Posted whenever `region` changes.
    ///
    /// The status-bar menu needs this. Verified in `ShotSumoApp`'s `MenuContent`: a `MenuBarExtra`
    /// evaluates its content body on the **first** open only, so an item whose enablement is
    /// computed in that body would be greyed out for the rest of the session no matter how many
    /// regions were captured afterwards. A `@State` mutation is what re-runs the body, and this
    /// notification is what drives one — the same mechanism the capture titles already use to pick
    /// up a rebound hotkey.
    static let didChangeNotification = Notification.Name("app.shotsumo.lastRegionDidChange")

    /// The remembered region, or `nil` when no region has been captured in this session.
    private(set) var region: LastRegion?

    init() {}

    /// Remembers `region` as the one a re-capture will repeat, replacing any earlier one.
    func record(_ region: LastRegion) {
        guard self.region != region else { return }
        self.region = region
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// Forgets the remembered region. Nothing in the app calls this today — it exists so the
    /// session-scoped lifetime above is expressible rather than only documented.
    func clear() {
        guard region != nil else { return }
        region = nil
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// The region to re-capture right now, or `nil` if there is none or it is no longer usable.
    /// Reads the live display list, so this is also what the menu item's enablement is driven from
    /// — an unplugged display disables the item without any extra bookkeeping.
    var usableRegion: LastRegion? {
        guard let region, region.isUsable(on: ScreenGeometry.current()) else { return nil }
        return region
    }

    /// Whether a re-capture is possible. Convenience over `usableRegion` for the menu item.
    var canRepeat: Bool { usableRegion != nil }
}
