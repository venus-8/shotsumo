import AppKit
import SwiftUI

// Swift mirror of design-system/tokens.json — keep in sync in the same PR.
// Raw hex/px live only in this file.

enum Theme {

    // MARK: - Brand colours (theme-aware)

    enum Color {
        static let accent = dyn(0xD63B22, 0xF1543A)
        static let accentDeep = dyn(0xB22E19, 0xD6412A)
        static let secondary = dyn(0x2C477C, 0x7C99DB)
        static let ink = dyn(0x211E19, 0xF2ECDD)
        static let inkSoft = dyn(0x6A6459, 0xA69D89)
        static let inkFaint = dyn(0x98917F, 0x736C5B)
        static let surface = dyn(0xF6F2EB, 0x201E16)
        static let line = dyn(0xDBD4C7, 0x322E23)
        /// The editor's empty-canvas checkerboard backdrop (issue #175) —
        /// `CheckerboardBackdropView`'s two alternating tile shades. Deliberately not derived from
        /// `surface`/`ground`-style tokens: the dark pair is darker than a literal invert of the
        /// light pair would give, tuned instead to keep the same contrast margin against `line`
        /// (the picture's hairline edge) that the flat field this backdrop replaced had — see that
        /// view's own doc comment for the reasoning.
        static let checkerTile = dyn(0xFFFFFF, 0x141414)
        static let checkerTileAlt = dyn(0xF2F2F2, 0x1C1C1C)
        /// Editor window edge hairlines — a light stroke with a dark one just inside it.
        /// Deliberately *not* appearance-aware: what sits on either side of that edge is an arbitrary
        /// screenshot and an arbitrary wallpaper, so the contrast has to come from the pair itself
        /// (whichever of the two reads against the neighbouring pixels) and not from light/dark mode.
        static let windowEdgeLight = NSColor(hex: 0xFFFFFF, alpha: 0.55)
        static let windowEdgeDark = NSColor(hex: 0x000000, alpha: 0.40)
        /// Semantic success — no dark variant in tokens.
        static let success = NSColor(hex: 0x4ADE80)
        /// Preferences row icon plate for full-screen capture — a deliberate one-off
        /// between accent and secondary on the wheel; theme-independent, no dark variant.
        static let platePurple = NSColor(hex: 0x8E5AC8)

        // SwiftUI mirrors for views that need `Color` rather than `NSColor`.
        static var accentSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: accent) }
        static var accentDeepSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: accentDeep) }
        static var secondarySwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: secondary) }
        static var inkSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: ink) }
        static var inkSoftSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: inkSoft) }
        static var inkFaintSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: inkFaint) }
        static var surfaceSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: surface) }
        static var lineSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: line) }
        static var successSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: success) }
        static var platePurpleSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: platePurple) }

        /// Theme-aware colour that resolves light/dark from the drawing appearance.
        static func dyn(_ light: UInt32, _ dark: UInt32) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    ? NSColor(hex: dark)
                    : NSColor(hex: light)
            }
        }
    }

    // MARK: - Annotation colours (absolute sRGB — baked into exported PNG, no dark variant)

    enum Annotation {
        static let red = NSColor(hex: 0xD63B22)
        static let blue = NSColor(hex: 0x2C477C)
        static let amber = NSColor(hex: 0xF5A623)
        static let green = NSColor(hex: 0x2FB463)
        static let ink = NSColor(hex: 0x1B1915)

        /// Palette order for the colour well (left → right).
        static let all: [NSColor] = [red, blue, amber, green, ink]

        /// The light half of a text annotation's legibility halo — see `TextAnnotation`, which
        /// picks between this and `ink` by the ink's own luma. Pure white rather than a tinted
        /// off-white: the rim's job is maximum separation from the ink, and every brand tint spends
        /// some of that.
        static let textHaloLight = NSColor(hex: 0xFFFFFF)

        /// Absolute sRGB `CGColor` for drawing/export (never appearance-dependent).
        static func cgColor(_ color: NSColor) -> CGColor {
            guard let srgb = color.usingColorSpace(.sRGB) else { return color.cgColor }
            return CGColor(
                srgbRed: srgb.redComponent,
                green: srgb.greenComponent,
                blue: srgb.blueComponent,
                alpha: srgb.alphaComponent
            )
        }

        static var redCG: CGColor { cgColor(red) }
        static var blueCG: CGColor { cgColor(blue) }
        static var amberCG: CGColor { cgColor(amber) }
        static var greenCG: CGColor { cgColor(green) }
        static var inkCG: CGColor { cgColor(ink) }
        static var textHaloLightCG: CGColor { cgColor(textHaloLight) }
        static var textHaloDarkCG: CGColor { cgColor(ink) }

        // SwiftUI mirrors for tokens reused as Preferences row icon plates.
        // Only these are bridged — the rest stay CG-only since canvas drawing/export never
        // needs a SwiftUI `Color`.
        static var amberSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: amber) }
        static var greenSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: green) }
        static var blueSwiftUI: SwiftUI.Color { SwiftUI.Color(nsColor: blue) }
    }

    // MARK: - Stroke widths (image pixels)

    enum Stroke {
        static let thin: CGFloat = 3
        static let medium: CGFloat = 6
        static let thick: CGFloat = 9

        /// Order for the stroke-width control (thin → thick).
        static let all: [CGFloat] = [thin, medium, thick]
    }

    // MARK: - Text annotation sizes (image pixels)

    /// Caption type sizes, in image pixels for the same reason stroke widths are: they are baked
    /// into the export at native resolution. Captures are retina, so these read at roughly half
    /// these numbers in points — 44px is a ~22pt caption on a 2× screenshot.
    ///
    /// Three of them, in the same order and the same count as `Stroke.all`, because the toolbar
    /// control is the same control: the stroke picker becomes the size picker while the text tool
    /// is selected (see `EditorToolbar`), so the two ladders have to line up index for index.

    enum TextSize {
        static let small: CGFloat = 28
        static let medium: CGFloat = 44
        static let large: CGFloat = 68

        /// Order for the size control (small → large).
        static let all: [CGFloat] = [small, medium, large]
    }

    // MARK: - Radius

    enum Radius {
        static let window: CGFloat = 12
        static let card: CGFloat = 16
        static let toolbar: CGFloat = 15
        static let button: CGFloat = 8
        static let field: CGFloat = 7
    }

    // MARK: - Spacing (8-pt grid)

    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    // MARK: - Fixed sizes

    enum Size {
        /// Editor toolbar button hit target. 28pt matches the height of the traffic-light band, so the
        /// title-bar toolbar row stays at its natural compact height instead of being
        /// stretched by a taller custom view; the retired floating pill used 34pt.
        static let toolbarButton: CGFloat = 28
        static let menuIcon: CGFloat = 17
        static let symbolPoint: CGFloat = 15
        /// Diameter of the aspect-ratio lock control inside the selection badge (issues #259,
        /// #263). Its own token rather than a reuse of `symbolPoint`: that one is an SF Symbol
        /// *point size* for toolbar glyphs, and this is a circular hit target with a hand-traced
        /// padlock in it. They happen to agree today; a change to either must not move the other.
        static let captureLockControl: CGFloat = 15

        // The four below size the eight grips drawn on a region selection that is waiting to be
        // confirmed (issue #322). They describe the *marks*, never the targets: what a press can
        // grab is `SelectionAdjustment.defaultHandleTolerance`, which is deliberately more
        // generous than anything drawn here and does not move when these do.

        /// Arm length of a corner grip's L-bracket — the viewfinder mark at each corner.
        static let captureHandleArm: CGFloat = 16
        /// Thickness of that bracket's arms. The bracket straddles the selection border, so half
        /// of this reaches outside the rectangle — which is why the overlay's invalidation rect is
        /// grown from these tokens rather than from a number typed next to it.
        static let captureHandleThickness: CGFloat = 3
        /// Diameter of an edge-midpoint grip's dot.
        static let captureHandleDot: CGFloat = 7
    }

    // MARK: - Type sizes

    enum TypeSize {
        /// Sheet/dialog heading — the paywall's "ShotSumo Pro" title and its plate glyph.
        static let sheetTitle: CGFloat = 17
        static let hud: CGFloat = 13
        static let zoom: CGFloat = 11
        static let menuItem: CGFloat = 13.5
        static let prefLabel: CGFloat = 13.5
        static let footnote: CGFloat = 11
    }

    // MARK: - Interactive capture overlay (absolute sRGB — no dark variant)
    //
    // The selection overlay is drawn on top of a frozen screenshot of the user's desktop, so the
    // system appearance says nothing useful about what sits underneath it: a light-mode Mac can be
    // showing a black terminal and a dark-mode Mac a white document. Like `Color.windowEdge*`,
    // these are deliberately theme-independent — the contrast comes from the scrim/ink pair itself.

    enum CaptureOverlay {
        /// Black scrim over the frozen frame, everywhere outside the current selection.
        static let scrimAlpha: CGFloat = 0.35
        /// Black pill behind the live size readout, so the digits read over any wallpaper.
        static let readoutScrimAlpha: CGFloat = 0.72
        /// Marquee border + readout text — pure white; alpha applied per use.
        static let ink = NSColor(hex: 0xFFFFFF)
        /// Scrim fill — pure black; alpha is `scrimAlpha` / `readoutScrimAlpha`.
        static let scrim = NSColor(hex: 0x000000)

        /// Solid fill behind the live selection-size badge (issue #259), reused as the fill of the
        /// idle hint bar's ratio-lock chip (issue #263) — the same accent marks both as the one
        /// clickable/read-live piece of chrome, badge or bar.
        ///
        /// The brand vermilion at its **light** value, deliberately absolute rather than
        /// `Color.accent`'s theme-aware pair — for the same reason `ink` and `scrim` above are
        /// absolute. The badge is drawn over an arbitrary frozen screenshot, so the system
        /// appearance says nothing about what it has to read against, and the dark-mode accent is
        /// a lighter, lower-contrast partner for the white text it carries. Same colour the
        /// window-pick border already uses, which is why the two interactive modes still look like
        /// one app.
        static let badge = Annotation.red
        /// Unit suffix inside the badge ("px"), one step back from the numbers it belongs to.
        static let badgeUnitAlpha: CGFloat = 0.82
        /// The ⌥-held point size, a secondary value on the same line (issue #259).
        static let badgeSecondaryAlpha: CGFloat = 0.62
        /// White hit-area behind the badge's aspect-ratio lock control, at rest (issue #263).
        static let lockControlAlpha: CGFloat = 0.16
        /// The same hit-area with a ratio engaged — brighter, same size, so the badge does not
        /// change width when a ratio locks.
        static let lockControlEngagedAlpha: CGFloat = 0.34

        /// The region selection's chrome — its border and all eight grips — over a **dark**
        /// backdrop (issue #322). Pure white, the colour the marquee has always been; kept as its
        /// own token rather than reusing `ink` because the two are now different jobs, and a change
        /// to what the readout is drawn in must not silently repaint the selection.
        static let chromeOnDark = NSColor(hex: 0xFFFFFF)
        /// The same chrome over a **light** backdrop: the macOS system blue.
        ///
        /// One flat colour chosen against what is actually behind it, rather than white furniture
        /// wearing a dark rim to survive every backdrop at once — a rim at three points across
        /// reads as a smudge, and on a white document the white mark it is protecting has already
        /// disappeared. Blue rather than black because the chrome has to read as an *instrument*
        /// laid over the picture; a black rectangle on a white page reads as part of the page.
        static let chromeOnLight = NSColor(hex: 0x0A84FF)

        static var chromeOnDarkCG: CGColor { Annotation.cgColor(chromeOnDark) }
        static var chromeOnLightCG: CGColor { Annotation.cgColor(chromeOnLight) }

        static var inkCG: CGColor { Annotation.cgColor(ink) }
        static var badgeCG: CGColor { Annotation.cgColor(badge) }
        /// Overlay ink at an explicit alpha — the badge's unit, secondary value and lock hit-area.
        static func inkCG(alpha: CGFloat) -> CGColor {
            Annotation.cgColor(ink.withAlphaComponent(alpha))
        }
        /// Scrim at an explicit alpha (the two alphas above are the only intended callers).
        static func scrimCG(alpha: CGFloat) -> CGColor {
            Annotation.cgColor(scrim.withAlphaComponent(alpha))
        }
        /// Window-pick highlight border. Reuses the brand vermilion rather than white so the two
        /// interactive modes are told apart at a glance.
        static var windowHighlightCG: CGColor { Annotation.redCG }
    }
}

// MARK: - Hex helpers (only place raw hex is parsed)

extension NSColor {
    /// 6-digit RGB hex (`0xRRGGBB`) in sRGB.
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    /// 6-digit hex string form (`"D63B22"` or `"#D63B22"`).
    convenience init?(hexString: String, alpha: CGFloat = 1.0) {
        var s = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        self.init(hex: value, alpha: alpha)
    }
}
