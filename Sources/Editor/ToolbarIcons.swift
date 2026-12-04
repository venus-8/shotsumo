import AppKit

/// Template icons for the editor toolbar. Custom drawings where SF Symbols are wrong or
/// missing (floppy save, mosaic pixelate); SF Symbol wrappers for the rest.
enum ToolbarIcons {
    private static func symbolConfig() -> NSImage.SymbolConfiguration {
        NSImage.SymbolConfiguration(pointSize: Theme.Size.symbolPoint, weight: .regular)
    }

    static func system(_ name: String, accessibilityDescription: String) -> NSImage {
        let base = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) ?? NSImage()
        return base.withSymbolConfiguration(symbolConfig()) ?? base
    }

    /// Classic 3.5″ floppy silhouette — the universal “Save” glyph (SF Symbols has none).
    static func floppyDisk(accessibilityDescription: String = "Save") -> NSImage {
        let side = Theme.Size.symbolPoint + 3 // ~18pt, matches SF Symbol optical size
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            let inset = rect.insetBy(dx: 1.2, dy: 1.2)
            let path = NSBezierPath(roundedRect: inset, xRadius: 1.6, yRadius: 1.6)
            // Metal body
            path.lineWidth = 1.4
            NSColor.black.setStroke()
            path.stroke()

            // Top shutter / metal slide
            let shutterH = inset.height * 0.28
            let shutter = NSRect(
                x: inset.minX + inset.width * 0.18,
                y: inset.minY,
                width: inset.width * 0.64,
                height: shutterH
            )
            NSBezierPath(rect: shutter).stroke()

            // Label window (bottom half)
            let label = NSRect(
                x: inset.minX + inset.width * 0.18,
                y: inset.maxY - inset.height * 0.42,
                width: inset.width * 0.64,
                height: inset.height * 0.28
            )
            let labelPath = NSBezierPath(roundedRect: label, xRadius: 1, yRadius: 1)
            labelPath.lineWidth = 1.2
            labelPath.stroke()

            // Hub ring
            let hubSide = inset.width * 0.22
            let hub = NSRect(
                x: inset.midX - hubSide / 2,
                y: inset.minY + shutterH + 1.5,
                width: hubSide,
                height: hubSide
            )
            let hubPath = NSBezierPath(ovalIn: hub)
            hubPath.lineWidth = 1.2
            hubPath.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    /// Mosaic / pixelate: a rounded frame filled with uneven pixel blocks — reads as redaction
    /// blur, not the SF “all apps” grid.
    static func pixelate(accessibilityDescription: String = "Pixelate") -> NSImage {
        let side = Theme.Size.symbolPoint + 3
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            let frame = rect.insetBy(dx: 1.0, dy: 1.0)
            let border = NSBezierPath(roundedRect: frame, xRadius: 2.2, yRadius: 2.2)
            border.lineWidth = 1.35
            NSColor.black.setStroke()
            border.stroke()

            // 4×4 mosaic of blocks with staggered sizes so it looks “pixelated”, not a UI grid.
            let pad: CGFloat = 2.0
            let inner = frame.insetBy(dx: pad, dy: pad)
            let cols = 4
            let rows = 4
            let gap: CGFloat = 0.7
            let cellW = (inner.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let cellH = (inner.height - gap * CGFloat(rows - 1)) / CGFloat(rows)

            // Opacities vary so the mosaic reads as content, not chrome.
            let alphas: [[CGFloat]] = [
                [0.95, 0.45, 0.75, 0.55],
                [0.50, 0.90, 0.35, 0.80],
                [0.85, 0.40, 0.95, 0.50],
                [0.55, 0.70, 0.45, 0.90],
            ]

            for r in 0..<rows {
                for c in 0..<cols {
                    let x = inner.minX + CGFloat(c) * (cellW + gap)
                    let y = inner.minY + CGFloat(r) * (cellH + gap)
                    let block = NSRect(x: x, y: y, width: cellW, height: cellH)
                    NSColor.black.withAlphaComponent(alphas[r][c]).setFill()
                    NSBezierPath(rect: block).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}

/// Toolbar button that never steals first-responder status, so editor ⌘-shortcuts keep working
/// after the user clicks a tool.
final class ToolbarIconButton: NSButton {
    /// Inset of the selection fill inside the 28×28 hit target — symmetric on all sides (issue #370).
    static let selectionHighlightInset = Theme.Space.xs / 2

    private var selectionFillColor: NSColor?

    override var acceptsFirstResponder: Bool { false }

    var isSelectionHighlightedForTesting: Bool { selectionFillColor != nil }

    /// Selected-tool chrome — painted in `draw(_:)` before `super` so the template image stays on top.
    func setSelectionHighlighted(_ highlighted: Bool, fillColor: NSColor?) {
        selectionFillColor = highlighted ? fillColor : nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let color = selectionFillColor {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let rect = bounds.insetBy(dx: Self.selectionHighlightInset, dy: Self.selectionHighlightInset)
                let path = NSBezierPath(
                    roundedRect: rect,
                    xRadius: Theme.Radius.button,
                    yRadius: Theme.Radius.button
                )
                color.setFill()
                path.fill()
            }
        }
        super.draw(dirtyRect)
    }

    /// Force a proper AX button so XCUITest can find toolbar controls by identifier even when
    /// the button is image-only / borderless (AppKit sometimes drops those from the tree).
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    /// XCUITest "clicks" on borderless toolbar icons often never reach `mouseDown` (the
    /// synthesized event misses the view's hit region in the title-bar toolbar). Prefer the
    /// AXPress path when the runner does send one, so a successful press still fires target/action.
    override func accessibilityPerformPress() -> Bool {
        if let action, let target {
            return NSApp.sendAction(action, to: target, from: self)
        }
        return super.accessibilityPerformPress()
    }
}
