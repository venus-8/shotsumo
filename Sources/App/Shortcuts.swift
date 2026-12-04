import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Global capture hotkey. Default ⌘⇧9 — ⌘⇧5/⌘⇧4/⌘⇧3 collide with the built-in
    /// macOS screenshot tools, so we deliberately avoid those.
    static let captureRegion = Self(
        "captureRegion",
        initial: .init(.nine, modifiers: [.command, .shift])
    )

    /// Global window-capture hotkey. Deliberately **no default**: an unbound name is simply
    /// never triggered, so the user opts in from Preferences instead of us claiming another
    /// system-wide chord on first launch.
    static let captureWindow = Self("captureWindow")

    /// Global full-screen (main display) capture hotkey. No default, as above.
    static let captureFullScreen = Self("captureFullScreen")

    /// Re-capture the region the last region capture used (issue #199). No default, as above —
    /// and it would be a poor first-launch chord besides, since it does nothing at all until a
    /// region has been captured in the session.
    static let captureLastRegion = Self("captureLastRegion")
}
