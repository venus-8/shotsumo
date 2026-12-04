import AppKit

/// A lightweight transient pill shown after copy/save (design mockup screen 03).
final class HUDView: NSView {
    /// - Parameters:
    ///   - text: Message body (unchanged from existing copy/save strings).
    ///   - showsSuccessTick: When true, a green checkmark precedes the label (Copied / Saved).
    ///   - accessibilityIdentifier: Defaults to the editor's own identifier so existing e2e
    ///     expectations are untouched; `CaptureToast` (issue #324) passes `"capture.hud"` so a
    ///     UI test can tell the two toasts apart — there is no editor window behind the capture
    ///     one to scope the query to.
    init(text: String, showsSuccessTick: Bool = false, accessibilityIdentifier: String = "editor.hud") {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        // Closest design-system radius to the mockup's 11pt pill.
        layer?.cornerRadius = Theme.Radius.window
        // XCUITest can wait for the toast after copy/save without parsing visual layout.
        setAccessibilityElement(true)
        setAccessibilityIdentifier(accessibilityIdentifier)
        setAccessibilityLabel(text)
        setAccessibilityRole(.staticText)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Theme.Space.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        if showsSuccessTick {
            let config = NSImage.SymbolConfiguration(pointSize: Theme.Size.symbolPoint, weight: .semibold)
            let image = (NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Success") ?? NSImage())
                .withSymbolConfiguration(config) ?? NSImage()
            let icon = NSImageView(image: image)
            icon.contentTintColor = Theme.Color.success
            icon.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(icon)
        }

        let label = NSTextField(labelWithString: text)
        label.textColor = .white
        label.font = .systemFont(ofSize: Theme.TypeSize.hud, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(label)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Space.l),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Space.l),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Theme.Space.s + 1),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(Theme.Space.s + 1)),
            // Keep long full-path HUD toasts readable without stretching the window.
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
