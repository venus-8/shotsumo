import AppKit
import SwiftUI
import KeyboardShortcuts

/// Preferences: rebind the capture hotkey, choose the auto-save folder and the image format
/// saves are written in.
/// Native `Form` in `.grouped` style, "native+" restyled: system chrome plus
/// System Settings-style leading icon plates per row and a vermilion switch tint. Superseded
/// design-public/mockups.html screen 04, which is marked outdated as of this change.
struct PreferencesView: View {
    // These seed the view's very first appearance only — the `Settings` scene reuses the same
    // window and `@State` across close/reopen rather than reconstructing this view, so a plain
    // property-declaration seed would go stale the moment something outside this window changes the
    // underlying value while it's closed. `.onAppear` below re-reads every one of them on each open
    // to cover that; the seeds here only matter for the one open where `.onAppear` and the seed race
    // (they don't — `.onAppear` always runs after the seed — but the seed is what the runtime uses
    // if it ever didn't). Add a seed and you add a line to `.onAppear` and to `importSettings()`.
    @State private var outputFolder = SettingsStore.outputFolder
    @State private var saveFormat = SettingsStore.saveFormat
    @State private var revealInFinderAfterSave = SettingsStore.revealInFinderAfterSave
    @State private var closeEditorAfterCopy = SettingsStore.closeEditorAfterCopy
    @State private var closeEditorAfterSave = SettingsStore.closeEditorAfterSave
    @State private var editorIdleCloseInterval = SettingsStore.editorIdleCloseInterval
    @State private var rememberLastToolAndStyle = SettingsStore.rememberLastToolAndStyle
    @State private var rememberAspectRatio = SettingsStore.rememberAspectRatio
    @State private var spotlightBorderEnabled = SettingsStore.spotlightBorderEnabled
    // Launch at login (issue #347) is deliberately NOT one of the `SettingsStore` seeds above —
    // see `LaunchAtLogin.swift`'s header for why the system, not `UserDefaults`, is the source of
    // truth here. `launchAtLoginState` is the *only* state this row keeps: the `Toggle` is driven
    // by `launchAtLoginBinding`, whose getter derives from it (`LaunchAtLoginRow.isOn`) and whose
    // setter is the one and only path into `LaunchAtLogin.setEnabled`. There is deliberately no
    // mirrored `Bool` and no re-entrancy guard flag any more (issue #348): a programmatic sync
    // assigns `launchAtLoginState` and structurally cannot reach the setter, so there is nothing
    // left for a guard to catch — and nothing that can leave a guard armed and swallow the user's
    // next real flip.
    @State private var launchAtLoginState = LaunchAtLogin.current
    @State private var launchAtLoginErrorMessage: String?
    // PAID_SURFACE gate (issue #125): 1.0.0 ships free with no Pro tier or purchase surface at
    // all, so the state backing them compiles out too. See project.yml's PAID_SURFACE comment for
    // how 2.0 turns it back on.
    #if PAID_SURFACE
    @State private var access = AccessGate.access
    #endif
    @State private var versionCopied = false

    var body: some View {
        Form {
            Section {
                hotkeyRow(
                    "Capture region",
                    subtitle: "Global shortcut — works from any app",
                    icon: "viewfinder",
                    iconColor: Theme.Color.accentSwiftUI,
                    for: .captureRegion
                )
                hotkeyRow(
                    "Capture window",
                    subtitle: "Not set by default",
                    icon: "macwindow",
                    iconColor: Theme.Color.secondarySwiftUI,
                    for: .captureWindow
                )
                hotkeyRow(
                    "Capture full screen",
                    subtitle: "Not set by default",
                    icon: "display",
                    iconColor: Theme.Color.platePurpleSwiftUI,
                    for: .captureFullScreen
                )
                hotkeyRow(
                    "Capture same region again",
                    subtitle: "Not set by default — repeats the last region you selected",
                    icon: "arrow.counterclockwise",
                    // Blue plate reuses the existing annotation token, like the folder row's
                    // amber — no colour added just for this row.
                    iconColor: Theme.Annotation.blueSwiftUI,
                    for: .captureLastRegion
                )
            } header: {
                Text("Capture Hotkeys")
            }

            Section {
                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Amber plate reuses the existing annotation token — no
                    // duplicate colour added just for this row.
                    iconPlate("folder.fill", color: Theme.Annotation.amberSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Folder")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        if let outputFolder {
                            Text(outputFolder.path)
                                .font(.system(size: Theme.TypeSize.footnote, design: .monospaced))
                                .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            // Issue #166: there is no default folder any more — the app asks the
                            // first time it needs one instead of pre-picking `~/Downloads`.
                            Text("Not chosen yet — you'll be asked the first time you save")
                                .font(.system(size: Theme.TypeSize.footnote))
                                .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                        }
                    }
                    Spacer(minLength: Theme.Space.s)
                    Button(outputFolder == nil ? "Choose…" : "Change…") { chooseFolder() }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Purple plate reuses the token the full-screen hotkey row already uses — no
                    // duplicate colour added just for this row.
                    iconPlate("photo.fill", color: Theme.Color.platePurpleSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Format")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        // Follows the selection instead of listing all three: the footnote has room
                        // for what the current choice means, not for a comparison of formats. ⌘C is
                        // not covered by this and says so nowhere here — the pasteboard is always
                        // PNG (see `Exporter.copyToPasteboard`), which is what every other app
                        // accepts, and a caveat about it would cost more attention than it is worth.
                        //
                        // When the stored choice is one the entitlement no longer covers, the line
                        // says what a save actually writes instead (issue #348). The picker keeps
                        // showing the stored choice — it is still the user's, and it comes back the
                        // moment Pro does — but the row may not go on describing a format
                        // `Exporter.effectiveFormat` silently substitutes away at save time.
                        Text(SaveFormatRow.footnote(for: saveFormat, isModernFormatAvailable: isModernFormatAvailable))
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Theme.Space.s)
                    // One row, one control: a segmented picker rather than three rows of radio
                    // buttons — the About block below (issue #163) leaves no vertical room, and
                    // three mutually exclusive short names are what a segmented control is for.
                    //
                    // AVIF and HEIC carry the same lock affordance as a Pro tool in the editor
                    // toolbar (issue #344): a 🔒 suffix rather than removing the segment, so the
                    // format still reads as a real choice, not one deleted from the app. Picking a
                    // locked segment does not persist it — `saveFormatBinding`'s setter refuses it
                    // and opens the paywall instead — and `Exporter.effectiveFormat` is the second,
                    // save-time half of this same gate, for a value already persisted before the
                    // segment locked.
                    Picker("", selection: saveFormatBinding) {
                        ForEach(SettingsStore.ImageFormat.allCases, id: \.self) { format in
                            Text(formatLabel(format)).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                    .accessibilityIdentifier("prefs.saveFormat")
                    .accessibilityLabel("Save format")
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Green plate reuses the existing annotation token — no
                    // duplicate colour added just for this row.
                    iconPlate("eye.fill", color: Theme.Annotation.greenSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reveal in Finder after save")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Jump to the file once it's written")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $revealInFinderAfterSave)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.revealInFinderAfterSave")
                        .accessibilityLabel("Reveal in Finder after save")
                        .onChange(of: revealInFinderAfterSave) { _, newValue in
                            SettingsStore.revealInFinderAfterSave = newValue
                        }
                }
            } header: {
                Text("Save Location")
            }

            Section {
                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Deep-accent plate — an existing Theme token (Theme.Color.accentDeepSwiftUI),
                    // not yet reused as a row icon colour elsewhere, so no new token is added here.
                    iconPlate("power", color: Theme.Color.accentDeepSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at login")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text(launchAtLoginFootnote)
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                            .fixedSize(horizontal: false, vertical: true)
                        // Only the `.requiresApproval` state has anywhere further for the user to
                        // go: the item is already registered, and only System Settings, not this
                        // toggle, can move it past that. Non-modal — no alert, just a link.
                        if LaunchAtLoginRow.showsSystemSettingsLink(launchAtLoginState) {
                            Button("Open System Settings…") {
                                LaunchAtLogin.openSystemSettingsLoginItems()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: Theme.TypeSize.footnote))
                            .accessibilityIdentifier("prefs.launchAtLogin.openSystemSettings")
                        }
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: launchAtLoginBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        // `.unavailable` means there is nothing `register()`/`unregister()` can do
                        // right now (see `LaunchAtLogin.State.unavailable`'s own doc comment) — the
                        // toggle has nothing to offer past showing that.
                        .disabled(!LaunchAtLoginRow.isInteractive(launchAtLoginState))
                        .accessibilityIdentifier("prefs.launchAtLogin")
                        .accessibilityLabel("Launch at login")
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Blue plate reuses the existing annotation token — no
                    // duplicate colour added just for this row.
                    iconPlate("doc.on.doc.fill", color: Theme.Annotation.blueSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Close editor after copy")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Automatically close the editor window once the screenshot is copied")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $closeEditorAfterCopy)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.closeEditorAfterCopy")
                        .accessibilityLabel("Close editor after copy")
                        .onChange(of: closeEditorAfterCopy) { _, newValue in
                            SettingsStore.closeEditorAfterCopy = newValue
                        }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Blue plate reuses the existing annotation token — no
                    // duplicate colour added just for this row.
                    iconPlate("square.and.arrow.down.fill", color: Theme.Annotation.blueSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Close editor after save")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Automatically close the editor window once the screenshot is saved")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $closeEditorAfterSave)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.closeEditorAfterSave")
                        .accessibilityLabel("Close editor after save")
                        .onChange(of: closeEditorAfterSave) { _, newValue in
                            SettingsStore.closeEditorAfterSave = newValue
                        }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Reuses the hotkey section's "Capture window" plate colour — no
                    // duplicate colour added just for this row.
                    iconPlate("paintbrush.pointed.fill", color: Theme.Color.secondarySwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Remember last tool and colour")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Start each capture with the tool, colour and stroke width you used last")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $rememberLastToolAndStyle)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.rememberLastToolAndStyle")
                        .accessibilityLabel("Remember last tool and colour")
                        .onChange(of: rememberLastToolAndStyle) { _, newValue in
                            SettingsStore.rememberLastToolAndStyle = newValue
                        }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Reuses the blue plate the two editor-behaviour rows above already carry — no
                    // duplicate colour added just for this row.
                    iconPlate("aspectratio", color: Theme.Annotation.blueSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Remember aspect ratio")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Keep the aspect-ratio lock for the next capture instead of starting free")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $rememberAspectRatio)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.rememberAspectRatio")
                        .accessibilityLabel("Remember aspect ratio")
                        .onChange(of: rememberAspectRatio) { _, newValue in
                            SettingsStore.rememberAspectRatio = newValue
                        }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Reuses the hotkey section's primary accent plate colour — no
                    // duplicate colour added just for this row. The glyph is the spotlight
                    // tool's own toolbar icon (`Tool.toolbarImage()`), so the row reads as
                    // "about the spotlight tool" at a glance.
                    iconPlate("rays", color: Theme.Color.accentSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show spotlight outline")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("Draw a border around the bright region, in the toolbar's colour and width")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    Toggle("", isOn: $spotlightBorderEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(Theme.Color.accentSwiftUI)
                        .accessibilityIdentifier("prefs.spotlightBorderEnabled")
                        .accessibilityLabel("Show spotlight outline")
                        .onChange(of: spotlightBorderEnabled) { _, newValue in
                            SettingsStore.spotlightBorderEnabled = newValue
                        }
                }

                HStack(alignment: .center, spacing: Theme.Space.m) {
                    // Amber plate reuses the folder row's colour above — a countdown-to-close is
                    // warning-adjacent, and no new colour is added just for this row.
                    iconPlate("hourglass", color: Theme.Annotation.amberSwiftUI)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Close idle editor windows")
                            .font(.system(size: Theme.TypeSize.prefLabel))
                        Text("An untouched window warns, then closes itself after this long")
                            .font(.system(size: Theme.TypeSize.footnote))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    }
                    Spacer(minLength: Theme.Space.s)
                    // A menu picker, not the segmented style `saveFormat` uses above: five choices
                    // (four intervals plus "Never") don't read as a row of short taps the way three
                    // format names do, and a dropdown is what System Settings itself uses for this
                    // exact shape of setting ("Turn display off after…").
                    Picker("", selection: $editorIdleCloseInterval) {
                        ForEach(SettingsStore.EditorIdleCloseInterval.allCases, id: \.self) { interval in
                            Text(interval.displayName).tag(interval)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .accessibilityIdentifier("prefs.editorIdleCloseInterval")
                    .accessibilityLabel("Close idle editor windows after")
                    .onChange(of: editorIdleCloseInterval) { _, newValue in
                        SettingsStore.editorIdleCloseInterval = newValue
                    }
                }
            } header: {
                Text("Editor Behavior")
            }

            Section {
                HStack(spacing: Theme.Space.m) {
                    Button("Export Settings…") { exportSettings() }
                        .accessibilityIdentifier("prefs.exportSettings")
                    Button("Import Settings…") { importSettings() }
                        .accessibilityIdentifier("prefs.importSettings")
                    Spacer(minLength: 0)
                }
            } header: {
                Text("Backup")
            } footer: {
                Text("Saves every preference and hotkey to a file, or restores them from one. The save folder isn't included, since macOS ties its permission to the Mac it was chosen on — pick it again after importing.")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
            }

            // Footer-only section (no row content): a grouped Form section with real row
            // content draws its own card, but an empty section body with just a `header:` /
            // `footer:` renders as plain trailing text under the last real card instead of a
            // boxed card of its own — right for an About block that is outbound links, not
            // settings (issue #163). Keeps everything in the form's own scroll flow as the last
            // element (it used to float via `.overlay(alignment: .bottom)`, which let it drift on
            // top of rows once the form scrolled).
            Section {
            } header: {
                Text("About")
            } footer: {
                VStack(spacing: Theme.Space.m) {
                    #if PAID_SURFACE
                    proFooterRow
                    #endif
                    // Build-identifier — click copies the string to the pasteboard. First in the
                    // About block per issue #163; genuinely useful when someone reports a bug.
                    Button(action: copyVersion) {
                        Text(versionCopied ? "Copied to clipboard" : buildInfo)
                            .font(.system(size: Theme.TypeSize.footnote, design: .monospaced).weight(.medium))
                            .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                            .contentTransition(.opacity)
                    }
                    .buttonStyle(.plain)
                    .help("Click to copy version")
                    webLinksRow
                    legalLinksRow
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .formStyle(.grouped)
        // Width is fixed; height is deliberately left to the form's own ideal size, which the
        // Settings scene is pinned to via `.windowResizability(.contentSize)` (ShotSumoApp).
        // The 460×409 ideal reported here was measured 2026-07-25 for the pre-icon-plate layout;
        // adding the row icon plates nudges row height slightly, but the mechanism —
        // contentSize pinning, no hardcoded height — adapts automatically, so this comment isn't
        // chasing an exact number on every row change.
        .frame(width: 460)
        .onAppear {
            // The `Settings` scene keeps this view's `@State` alive across close/reopen instead of
            // tearing it down — macOS reuses the same window and view identity, so the seeds in
            // the property declarations above only ever run once, at the very first open.
            // Anything changed from outside this window while it was closed (the editor's
            // first-⌘S sheet choosing a folder via `OutputFolderPicker`, or a future settings
            // writer) would then show its stale opening value forever. Re-read every one of them
            // here so each reopen reflects what `SettingsStore` actually holds right now.
            outputFolder = SettingsStore.outputFolder
            saveFormat = SettingsStore.saveFormat
            revealInFinderAfterSave = SettingsStore.revealInFinderAfterSave
            closeEditorAfterCopy = SettingsStore.closeEditorAfterCopy
            closeEditorAfterSave = SettingsStore.closeEditorAfterSave
            editorIdleCloseInterval = SettingsStore.editorIdleCloseInterval
            rememberLastToolAndStyle = SettingsStore.rememberLastToolAndStyle
            rememberAspectRatio = SettingsStore.rememberAspectRatio
            spotlightBorderEnabled = SettingsStore.spotlightBorderEnabled
            // Launch at login reads real `SMAppService` status, not a `SettingsStore` seed, but
            // the same staleness applies: the user could have flipped it in System Settings while
            // this window was closed.
            syncLaunchAtLoginState()
            #if PAID_SURFACE
            // Re-read access in case the entitlement or the grandfathering verdict resolved (or a
            // debug override was flipped) between opens.
            access = AccessGate.access
            #endif
        }
        // The user can add or remove the login item from System Settings > General > Login Items
        // while this window stays open and merely loses focus — unlike every other row here,
        // nothing routes that change back through this app, so `.onAppear` alone (which only fires
        // on open/reopen) would miss it. Re-checking on every reactivation catches it without
        // polling.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            syncLaunchAtLoginState()
        }
        // PAID_SURFACE gate (issue #125): with the flag off there is no tier and no entitlement
        // notification, so this modifier compiles out. The paywall itself is not presented from
        // here — `PaywallPresenter` owns the one presentation there is, so Preferences and a
        // blocked capture cannot put two of them on screen.
        #if PAID_SURFACE
        // The tier can change while this window is open — a purchase in the sheet, a restore, or a
        // renewal/revocation arriving on `Transaction.updates`.
        .onReceive(NotificationCenter.default.publisher(for: .proEntitlementDidChange)) { _ in
            access = AccessGate.access
        }
        #endif
    }

    /// Website / What's new / Send feedback, as one footnote line in the About block — the
    /// product-links row (issue #163; regrouped to two rows once the roadmap link was removed,
    /// see issue #274/#281). All three are ShotSumo's own outbound links, grouped apart from the
    /// second row's support/legal ones. Feedback is a shared web form, not an email address — why
    /// there is no `mailto:` anywhere in the app.
    private var webLinksRow: some View {
        HStack(spacing: Theme.Space.xs) {
            aboutLink("Website", LegalLinks.website, id: "website")
            aboutSeparator
            aboutLink("What's new", LegalLinks.whatsNew, id: "whatsNew")
            aboutSeparator
            aboutLink("Send feedback", LegalLinks.feedback, id: "feedback")
        }
    }

    /// Support / Privacy / Terms, as one footnote line in the About block — the support/legal row.
    ///
    /// Neither of the two groups in this footer is its own `Section`: these are outbound links,
    /// not settings, and a titled card per group would read as more groups of preferences. The
    /// footer band they join already holds the same kind of thing — the version line, and
    /// `proFooterRow` under `PAID_SURFACE`.
    private var legalLinksRow: some View {
        HStack(spacing: Theme.Space.xs) {
            aboutLink("Support", LegalLinks.support, id: "support")
            aboutSeparator
            aboutLink("Privacy", LegalLinks.privacyPolicy, id: "privacy")
            aboutSeparator
            aboutLink("Terms", LegalLinks.termsOfUse, id: "terms")
        }
    }

    private func aboutLink(_ title: String, _ url: URL, id: String) -> some View {
        Link(title, destination: url)
            .font(.system(size: Theme.TypeSize.footnote))
            .accessibilityIdentifier("prefs.about.\(id)")
    }

    private var aboutSeparator: some View {
        Text("·")
            .font(.system(size: Theme.TypeSize.footnote))
            .foregroundStyle(Theme.Color.inkFaintSwiftUI)
            .accessibilityHidden(true)
    }

    #if PAID_SURFACE
    /// The window's only purchase entry point, and deliberately a quiet one: a single line of
    /// footnote text under the last card, in the same footer band as the version string.
    @ViewBuilder
    private var proFooterRow: some View {
        switch access {
        case .subscription:
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.accentSwiftUI)
                Text("ShotSumo Pro is active")
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                Button("Manage") { PaywallPresenter.present() }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.TypeSize.footnote))
            }
        case .earlyInstall:
            // Deliberately not a "Pro" badge: nothing was bought (issue #126), and the row still
            // leads with that fact. A grandfathered install never has to pay, and it may.
            // "Subscribe anyway" is the quiet, still-unbadged purchase control for someone who
            // wants to support the app (issue #205).
            // The sentence plus "Subscribe anyway" routinely overflows one line at this 460pt-wide
            // form's usable width, so the control drops to its own line rather than silently
            // truncating the sentence that explains why Pro is free here.
            VStack(spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: Theme.TypeSize.footnote))
                        .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    Text("ShotSumo Pro, free — you installed ShotSumo before the subscription")
                        .font(.system(size: Theme.TypeSize.footnote))
                        .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                }
                Button("Subscribe anyway") { PaywallPresenter.present() }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.TypeSize.footnote))
                    .help("You already have ShotSumo Pro — subscribing only supports development")
                    .accessibilityIdentifier("prefs.subscribeAnyway")
            }
        case .unverified:
            // The app is open but nothing could be confirmed, and this row says exactly that
            // rather than claiming a purchase — the one thing it must not do is congratulate
            // someone on an entitlement we never saw. Restore is put one click away because that
            // is the recovery path: `AppStore.sync()` repairs the receipt the resolution failed on,
            // and offering it here is what makes failing open a state a user can get *out* of
            // instead of one they are quietly parked in. The button opens the paywall, where the
            // Restore Purchases control lives — `PaywallPresenter` owns the only presentation
            // there is, so this cannot put a second restore path on screen.
            // The sentence plus "Restore" routinely overflows one line at this 460pt-wide form's
            // usable width, so the control drops to its own line rather than silently truncating
            // the sentence that explains why access is currently unverified.
            VStack(spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: Theme.TypeSize.footnote))
                        .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                    Text("ShotSumo Pro — your purchase could not be confirmed with the App Store")
                        .font(.system(size: Theme.TypeSize.footnote))
                        .foregroundStyle(Theme.Color.inkSoftSwiftUI)
                }
                Button("Restore") { PaywallPresenter.present() }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.TypeSize.footnote))
            }
        case nil:
            Button("Get ShotSumo Pro") { PaywallPresenter.present() }
                .buttonStyle(.link)
                .font(.system(size: Theme.TypeSize.footnote))
                .accessibilityIdentifier("prefs.showPaywall")
        }
    }
    #endif

    /// One "icon + label + footnote / recorder" row of the hotkey section.
    private func hotkeyRow(
        _ label: String,
        subtitle: String,
        icon: String,
        iconColor: SwiftUI.Color,
        for name: KeyboardShortcuts.Name
    ) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            iconPlate(icon, color: iconColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: Theme.TypeSize.prefLabel))
                Text(subtitle)
                    .font(.system(size: Theme.TypeSize.footnote))
                    .foregroundStyle(Theme.Color.inkSoftSwiftUI)
            }
            Spacer(minLength: Theme.Space.s)
            KeyboardShortcuts.Recorder(for: name)
        }
    }

    /// System Settings-style leading row icon: a 22×22 rounded-square colour plate (corner
    /// radius 6, matching the System Settings row-icon idiom) with a white SF Symbol centered
    /// on it.
    private func iconPlate(_ systemName: String, color: SwiftUI.Color) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(color)
            .frame(width: 22, height: 22)
            .overlay {
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
            }
    }

    /// The "Launch at login" row's footnote text — a thrown `register()`/`unregister()` error takes
    /// priority over the state-derived text, since it's the more specific, more actionable thing to
    /// tell the user right after they hit it.
    private var launchAtLoginFootnote: String {
        LaunchAtLoginRow.footnote(for: launchAtLoginState, errorMessage: launchAtLoginErrorMessage)
    }

    /// `launchAtLoginBinding`'s setter, and the **only** caller of `LaunchAtLogin.setEnabled`.
    /// A binding setter runs when — and only when — something writes through the binding, which
    /// here is exactly one thing: the user moving the switch. A programmatic sync writes
    /// `launchAtLoginState` directly and can never land here (issue #348).
    private func applyLaunchAtLoginChange(_ enabled: Bool) {
        launchAtLoginErrorMessage = nil
        do {
            try LaunchAtLogin.setEnabled(enabled)
        } catch {
            // Surfaced in the row's footnote rather than swallowed (issue #347's own requirement)
            // — `syncLaunchAtLoginState()` right below then corrects the toggle back to whatever
            // `SMAppService` actually ended up at, which for a failed call is unchanged from before.
            launchAtLoginErrorMessage = error.localizedDescription
        }
        syncLaunchAtLoginState()
    }

    /// Re-reads the real `SMAppService` status into the row's one piece of `@State`. Called from
    /// `.onAppear`, from `didBecomeActive` (the user can flip the login item in System Settings
    /// while this window is open), and after every `register()`/`unregister()` attempt above.
    ///
    /// Assigns unconditionally, with no guard flag and no before/after comparison: the `Toggle`'s
    /// getter derives from this value, so a sync is a plain state write with no handler behind it.
    /// Two syncs whose deltas cancel out therefore leave nothing armed and swallow nothing — the
    /// failure mode the removed `isSyncingLaunchAtLoginFromSystem` flag had (issue #348).
    private func syncLaunchAtLoginState() {
        launchAtLoginState = LaunchAtLogin.current
    }

    /// The `Toggle`'s binding. Its setter is the sole route to `LaunchAtLogin.setEnabled`, and its
    /// getter is a pure function of the last synced `SMAppService` status — so "what the switch
    /// shows" can only ever be what the system last reported, and "what the app registers" can
    /// only ever be a user gesture.
    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { LaunchAtLoginRow.isOn(self.launchAtLoginState) },
            set: { self.applyLaunchAtLoginChange($0) }
        )
    }

    /// The save-format picker's binding — the same shape, for the same reason (issue #348). The
    /// setter is the only thing that writes `SettingsStore.saveFormat` or opens the paywall, and
    /// it is only ever reached by the user touching the segmented control; `.onAppear` and
    /// `importSettings()` assign `saveFormat` directly and structurally cannot enter it.
    ///
    /// Rejecting a pick assigns `@State` too — but a plain assignment, not a write through this
    /// binding, so the revert cannot re-enter the setter. That is what makes a locked *stored*
    /// format a terminal state instead of the ping-pong the old `onChange` produced.
    private var saveFormatBinding: Binding<SettingsStore.ImageFormat> {
        Binding(
            get: { self.saveFormat },
            set: { requested in
                let outcome = SaveFormatRow.pick(
                    requested,
                    stored: self.saveFormat,
                    isModernFormatAvailable: self.isModernFormatAvailable
                )
                if let persisted = outcome.persisted {
                    SettingsStore.saveFormat = persisted
                }
                self.saveFormat = outcome.selection
                if outcome.opensPaywall {
                    EditorAccess.promptToUnlock(.modernImageFormats)
                }
            }
        )
    }

    /// The one place this view asks the entitlement seam — the same one the editor toolbar asks,
    /// so Preferences and the toolbar can never disagree about what is unlocked.
    private var isModernFormatAvailable: Bool {
        EditorAccess.isAvailable(.modernImageFormats)
    }

    private func formatLabel(_ format: SettingsStore.ImageFormat) -> String {
        SaveFormatRow.isLocked(format, isModernFormatAvailable: isModernFormatAvailable)
            ? "\(format.displayName) 🔒"
            : format.displayName
    }

    private var buildInfo: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let rev = Bundle.main.object(forInfoDictionaryKey: "GitRevision") as? String ?? "?"
        return "ShotSumo \(version) (build \(build)) · \(rev)"
    }

    private func copyVersion() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(buildInfo, forType: .string)
        versionCopied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.4))
            versionCopied = false
        }
    }

    /// Routed through `OutputFolderPicker` (issue #166) rather than a hand-rolled `NSOpenPanel`,
    /// so this row's chooser and the editor's first-save chooser stay identical. The reason passed
    /// distinguishes a deliberate "Change…" on a folder that already works (no special wording —
    /// the user asked for this themselves) from the two cases `resolvedOutputFolder` can report
    /// when this row is showing "Not chosen yet": never picked at all, or picked and since lost.
    private func chooseFolder() {
        let reason: OutputFolderPicker.Reason?
        switch SettingsStore.resolvedOutputFolder {
        case .resolved:
            reason = nil
        case .neverChosen:
            reason = .neverChosen
        case .unavailable:
            reason = .unavailable
        }
        guard let url = OutputFolderPicker.presentModally(reason: reason) else { return }
        SettingsStore.outputFolder = url
        // Re-read rather than assigning `url` straight back: the setter swallows a `bookmarkData`
        // failure (logs and returns, see `SettingsStore.outputFolder`'s setter), so `url` is not
        // proof the folder was actually persisted. Reading it back shows `nil` in that case — the
        // same thing the row will show on the next relaunch — instead of a row that claims success
        // for a folder `resolvedOutputFolder` no longer has a bookmark for.
        outputFolder = SettingsStore.outputFolder
    }

    /// Export button (issue #297): `SettingsBackup` owns the panel, the encode and the write, and
    /// raises its own alert on failure — there is nothing left to reflect in this view's `@State`
    /// on success, since exporting reads the live stores without changing them.
    private func exportSettings() {
        SettingsBackup.presentExportPanel()
    }

    /// Import button (issue #297): on success, re-read every seed this view's `.onAppear` reads —
    /// the same reasoning as `chooseFolder()` above, but for all of Preferences at once, since an
    /// import can change every one of them in a single stroke. The hotkey recorders need no such
    /// refresh: `KeyboardShortcuts.Recorder` reads its own package's storage directly and updates
    /// itself once `SettingsBackup.apply(_:)` calls `setShortcut(_:for:)`. Launch at login needs no
    /// refresh here either, but for the opposite reason: it isn't part of what `SettingsBackup`
    /// restores at all (see `LaunchAtLogin.swift`'s header) — an import can't have changed it.
    ///
    /// Every assignment below is a plain `@State` write, never a write through a row's binding, so
    /// none of them can persist anything or open the paywall (issue #348: importing a backup whose
    /// `saveFormat` the current entitlement doesn't cover used to overwrite the imported value with
    /// the old one and raise a paywall the user never asked for).
    private func importSettings() {
        guard SettingsBackup.presentImportPanel() else { return }
        outputFolder = SettingsStore.outputFolder
        saveFormat = SettingsStore.saveFormat
        revealInFinderAfterSave = SettingsStore.revealInFinderAfterSave
        closeEditorAfterCopy = SettingsStore.closeEditorAfterCopy
        closeEditorAfterSave = SettingsStore.closeEditorAfterSave
        editorIdleCloseInterval = SettingsStore.editorIdleCloseInterval
        rememberLastToolAndStyle = SettingsStore.rememberLastToolAndStyle
        rememberAspectRatio = SettingsStore.rememberAspectRatio
        spotlightBorderEnabled = SettingsStore.spotlightBorderEnabled
    }
}

/// The save-format row's decision rules, lifted out of the view so they can be asserted without
/// SwiftUI (issue #348) — the same reason `Exporter.effectiveFormat` and
/// `AccessGate.access(hasSubscription:earlyInstall:)` are functions of an explicit answer rather
/// than of their own live mirror. `isModernFormatAvailable` is always
/// `EditorAccess.isAvailable(.modernImageFormats)` in the app; nothing here reads it itself.
enum SaveFormatRow {

    /// What one pick resolves to. `persisted == nil` means "write nothing to `SettingsStore`" —
    /// distinct from persisting the value the row falls back to, because a rejected pick must
    /// leave the stored choice exactly as it was (issue #348's imported-format defect: the old
    /// handler's revert wrote the fallback back over a just-imported value).
    struct Outcome: Equatable {
        /// What the picker shows after the pick.
        var selection: SettingsStore.ImageFormat
        /// What to write to `SettingsStore`, or `nil` to write nothing.
        var persisted: SettingsStore.ImageFormat?
        /// Whether the paywall opens.
        var opensPaywall: Bool
    }

    /// Whether `format` needs a subscription right now (issue #344). PNG never does; AVIF and HEIC
    /// do unless the entitlement seam says otherwise.
    static func isLocked(
        _ format: SettingsStore.ImageFormat,
        isModernFormatAvailable: Bool
    ) -> Bool {
        format != .png && !isModernFormatAvailable
    }

    /// A **user's** pick of `requested` while the store holds `stored`.
    ///
    /// A locked pick is refused: nothing is persisted, the paywall opens, and the row falls back
    /// to `stored` — *whatever* `stored` is. A locked `stored` is a legitimate terminal state (a
    /// lapsed subscription, or a format chosen while it was free), so falling back to it is the
    /// end of the interaction, not a second pick to reject. There is no "revert to the previous
    /// value and re-evaluate" step here at all, which is the ping-pong this replaces.
    ///
    /// There is deliberately no counterpart for a programmatic sync: a sync assigns the view's
    /// `@State` directly and never consults this type, so it cannot persist or prompt by
    /// construction rather than by a flag someone has to remember to check.
    static func pick(
        _ requested: SettingsStore.ImageFormat,
        stored: SettingsStore.ImageFormat,
        isModernFormatAvailable: Bool
    ) -> Outcome {
        guard isLocked(requested, isModernFormatAvailable: isModernFormatAvailable) else {
            return Outcome(selection: requested, persisted: requested, opensPaywall: false)
        }
        return Outcome(selection: stored, persisted: nil, opensPaywall: true)
    }

    /// The row's footnote.
    ///
    /// Normally the stored format's own one-line summary. When the entitlement no longer covers it,
    /// `Exporter.effectiveFormat` substitutes a different format at save time — so the line names
    /// what a save actually writes instead of describing one that will never be produced. Asks
    /// `Exporter.effectiveFormat` rather than restating its rule, so the row cannot drift from the
    /// save path it is reporting on.
    static func footnote(
        for stored: SettingsStore.ImageFormat,
        isModernFormatAvailable: Bool
    ) -> String {
        let effective = Exporter.effectiveFormat(
            stored,
            isModernFormatAvailable: isModernFormatAvailable
        )
        guard effective != stored else { return stored.summary }
        return "\(stored.displayName) needs ShotSumo Pro — saves are written as "
            + "\(effective.displayName) until you unlock it."
    }
}

/// The "Launch at login" row's rules (issue #347, made re-entrancy-proof by #348) — pure functions
/// of the last synced `LaunchAtLogin.State`, so the `Toggle` binding's getter, the `.disabled`
/// modifier and the footnote are all derived rather than mirrored in `@State` of their own.
enum LaunchAtLoginRow {

    /// Whether the switch reads as on. Only `.enabled` does: `.requiresApproval` means the item is
    /// registered but will *not* run at login, so showing it on would be the same kind of lie the
    /// save-format footnote above exists to stop.
    static func isOn(_ state: LaunchAtLogin.State) -> Bool {
        state == .enabled
    }

    /// Whether the switch can be moved at all. `.unavailable` means there is nothing
    /// `register()`/`unregister()` can do right now.
    static func isInteractive(_ state: LaunchAtLogin.State) -> Bool {
        state != .unavailable
    }

    /// Only `.requiresApproval` has anywhere further for the user to go — the item is already
    /// registered, and only System Settings, not this toggle, can move it past that.
    static func showsSystemSettingsLink(_ state: LaunchAtLogin.State) -> Bool {
        state == .requiresApproval
    }

    /// A thrown `register()`/`unregister()` error takes priority over the state-derived text: it is
    /// the more specific, more actionable thing to tell the user right after they hit it.
    static func footnote(for state: LaunchAtLogin.State, errorMessage: String?) -> String {
        if let errorMessage {
            return errorMessage
        }
        switch state {
        case .enabled:
            return "ShotSumo starts automatically when you log in"
        case .disabled:
            return "Off by default — turn on to start ShotSumo automatically at login"
        case .requiresApproval:
            return "Needs your approval in System Settings > General > Login Items"
        case .unavailable:
            return "Not available right now"
        }
    }
}
