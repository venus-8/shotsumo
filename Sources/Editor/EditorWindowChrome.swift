import AppKit
import CoreGraphics

/// Shared geometry for matching the editor window's content area to the system window's bottom
/// corners (issue #370).
enum EditorWindowChrome {

    /// Bottom corner radius of the content area, concentric with the window frame when AppKit
    /// exposes it on the theme frame layer; otherwise `Theme.Radius.window`.
    static func bottomCornerRadius(for window: NSWindow?) -> CGFloat {
        guard let window else { return Theme.Radius.window }
        if let layer = window.contentView?.superview?.layer, layer.cornerRadius > 0 {
            return layer.cornerRadius
        }
        return Theme.Radius.window
    }

    /// Inner radius for a stroke drawn `inset` points inside an outer rounded corner.
    static func concentricCornerRadius(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(outer - inset, 0)
    }

    /// Filled path: square top edge, rounded bottom corners only — clips the editor content stack.
    static func bottomRoundedRectPath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
        guard radius > 0, rect.width > 0, rect.height > 0 else {
            return CGPath(rect: rect, transform: nil)
        }

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(
            center: CGPoint(x: rect.minX + radius, y: rect.minY + radius),
            radius: radius,
            startAngle: .pi,
            endAngle: 3 * .pi / 2,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius),
            radius: radius,
            startAngle: 3 * .pi / 2,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    /// Open path for the bottom + side hairlines in `WindowEdgeOverlay` (top edge omitted).
    static func bottomEdgeStrokePath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
        guard rect.width > radius * 2, rect.height > radius else {
            return CGMutablePath()
        }

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(
            center: CGPoint(x: rect.minX + radius, y: rect.minY + radius),
            radius: radius,
            startAngle: .pi,
            endAngle: 3 * .pi / 2,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius),
            radius: radius,
            startAngle: 3 * .pi / 2,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

/// Clips checkerboard, canvas and edge overlay to the window's bottom corner radius (issue #370).
final class EditorContentContainerView: NSView {
    private let maskLayer = CAShapeLayer()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.mask = maskLayer
        updateBottomCornerMask()
    }

    override func layout() {
        super.layout()
        updateBottomCornerMask()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateBottomCornerMask()
    }

    private func updateBottomCornerMask() {
        let radius = EditorWindowChrome.bottomCornerRadius(for: window)
        maskLayer.path = EditorWindowChrome.bottomRoundedRectPath(in: bounds, cornerRadius: radius)
    }
}
