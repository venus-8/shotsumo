import XCTest

@testable import ShotSumo

/// The two Preferences rows whose decision logic used to live inline in a SwiftUI `onChange`
/// handler, and is now a pure function each: the save-format picker (issue #348) and the
/// "Launch at login" toggle (issue #347, hardened by #348).
///
/// **Nothing here touches `UserDefaults`, `SMAppService`, or the paywall.** That is the point of
/// extracting the rules: `SaveFormatRow` and `LaunchAtLoginRow` decide, and the view's two binding
/// setters are the only things that act on the decision. Neither rule type reads a store or a
/// service of its own, so this file needs no `DefaultsSnapshot` — unlike `SettingsStoreTests` and
/// friends, it has no real state to put back (see `TestSupport.swift`).

// MARK: - Save format

final class SaveFormatRowTests: XCTestCase {

    /// A stand-in for the view's save-format row, wired exactly the way `saveFormatBinding` is: a
    /// selection, the store behind it, and the two side effects the setter can produce.
    ///
    /// `userPicked` is the binding's setter — the only route to a store write or a paywall.
    /// `sync` is `.onAppear`/`importSettings()` — a plain assignment that never consults
    /// `SaveFormatRow.pick` at all. That asymmetry is the fix; these tests exist to hold it.
    private struct RowModel {
        var stored: SettingsStore.ImageFormat
        var selection: SettingsStore.ImageFormat
        var isModernFormatAvailable: Bool
        private(set) var paywallCount = 0

        init(stored: SettingsStore.ImageFormat, isModernFormatAvailable: Bool) {
            self.stored = stored
            self.selection = stored
            self.isModernFormatAvailable = isModernFormatAvailable
        }

        mutating func userPicked(_ requested: SettingsStore.ImageFormat) {
            let outcome = SaveFormatRow.pick(
                requested,
                stored: selection,
                isModernFormatAvailable: isModernFormatAvailable
            )
            if let persisted = outcome.persisted {
                stored = persisted
            }
            selection = outcome.selection
            if outcome.opensPaywall {
                paywallCount += 1
            }
        }

        /// `.onAppear` and `importSettings()`: re-read the store into the row's state. No decision,
        /// no store write, no paywall — there is no code path from here into `pick`.
        mutating func sync() {
            selection = stored
        }
    }

    // MARK: Accepted picks

    func testPngIsNeverLocked() {
        XCTAssertFalse(SaveFormatRow.isLocked(.png, isModernFormatAvailable: false))
        XCTAssertFalse(SaveFormatRow.isLocked(.png, isModernFormatAvailable: true))
    }

    func testModernFormatsAreLockedOnlyWithoutTheEntitlement() {
        XCTAssertTrue(SaveFormatRow.isLocked(.avif, isModernFormatAvailable: false))
        XCTAssertTrue(SaveFormatRow.isLocked(.heic, isModernFormatAvailable: false))
        XCTAssertFalse(SaveFormatRow.isLocked(.avif, isModernFormatAvailable: true))
        XCTAssertFalse(SaveFormatRow.isLocked(.heic, isModernFormatAvailable: true))
    }

    func testAnUnlockedPickIsPersistedAndDoesNotPrompt() {
        var row = RowModel(stored: .png, isModernFormatAvailable: true)
        row.userPicked(.heic)
        XCTAssertEqual(row.stored, .heic)
        XCTAssertEqual(row.selection, .heic)
        XCTAssertEqual(row.paywallCount, 0)
    }

    func testPngIsAlwaysPersistable() {
        var row = RowModel(stored: .avif, isModernFormatAvailable: false)
        row.userPicked(.png)
        XCTAssertEqual(row.stored, .png)
        XCTAssertEqual(row.selection, .png)
        XCTAssertEqual(row.paywallCount, 0)
    }

    // MARK: Rejected picks

    func testALockedPickPersistsNothingAndFallsBackToTheStoredFormat() {
        var row = RowModel(stored: .png, isModernFormatAvailable: false)
        row.userPicked(.heic)
        XCTAssertEqual(row.stored, .png, "a refused pick must not write anything to the store")
        XCTAssertEqual(row.selection, .png)
        XCTAssertEqual(row.paywallCount, 1)
    }

    /// Issue #348's ping-pong: `.avif` stored with no entitlement (a lapsed subscription, or AVIF
    /// chosen while the format was free) and the user clicks "HEIC 🔒". The old handler reverted
    /// to `oldValue` without checking whether `oldValue` was itself locked, and the revert was a
    /// change that got rejected in turn, forever.
    ///
    /// A locked *stored* format is a legitimate terminal state. The pick is refused exactly once,
    /// the row settles back on `.avif`, and nothing re-enters the decision.
    func testALockedPickWhileTheStoredFormatIsAlsoLockedSettlesAfterOnePrompt() {
        var row = RowModel(stored: .avif, isModernFormatAvailable: false)
        row.userPicked(.heic)
        XCTAssertEqual(row.selection, .avif, "the row falls back to the stored format, locked or not")
        XCTAssertEqual(row.stored, .avif, "the locked stored choice survives — it is still the user's")
        XCTAssertEqual(row.paywallCount, 1, "exactly one prompt, not one per bounce")
    }

    /// The same pair the other way round, since the old bug was symmetric.
    func testTheReverseLockedPairAlsoSettlesAfterOnePrompt() {
        var row = RowModel(stored: .heic, isModernFormatAvailable: false)
        row.userPicked(.avif)
        XCTAssertEqual(row.selection, .heic)
        XCTAssertEqual(row.stored, .heic)
        XCTAssertEqual(row.paywallCount, 1)
    }

    /// The row falling back onto a locked format must not arm a second rejection. Picking the
    /// locked format that is *already* selected is a no-op pick, not a fresh refusal chain.
    func testRepickingTheAlreadySelectedLockedFormatPromptsOnceAndChangesNothing() {
        var row = RowModel(stored: .avif, isModernFormatAvailable: false)
        row.userPicked(.avif)
        XCTAssertEqual(row.selection, .avif)
        XCTAssertEqual(row.stored, .avif)
        XCTAssertEqual(row.paywallCount, 1, "one gesture, one prompt")
    }

    // MARK: Programmatic sync

    /// Issue #348's imported-format defect: `importSettings()` assigned the freshly imported value
    /// into the row's `@State`, which fired the picker's `onChange`, which rejected it, wrote the
    /// old value back over the import, and raised a paywall the user never asked for (they clicked
    /// Import, not a lock).
    ///
    /// A sync now writes state and nothing else — there is no path from it into `pick`.
    func testAProgrammaticSyncOfALockedStoredFormatPersistsNothingAndDoesNotPrompt() {
        var row = RowModel(stored: .png, isModernFormatAvailable: false)
        // What `SettingsBackup.apply` does to the store, out from under this view.
        row.stored = .heic
        row.sync()
        XCTAssertEqual(row.stored, .heic, "the imported format survives the re-read")
        XCTAssertEqual(row.selection, .heic)
        XCTAssertEqual(row.paywallCount, 0, "a re-read is not a user gesture")
    }

    func testRepeatedSyncsNeverPrompt() {
        var row = RowModel(stored: .avif, isModernFormatAvailable: false)
        row.sync()
        row.sync()
        row.sync()
        XCTAssertEqual(row.paywallCount, 0)
        XCTAssertEqual(row.stored, .avif)
    }

    // MARK: Footnote truth

    func testFootnoteIsTheFormatSummaryWhenNothingIsSubstituted() {
        XCTAssertEqual(
            SaveFormatRow.footnote(for: .png, isModernFormatAvailable: false),
            SettingsStore.ImageFormat.png.summary
        )
        XCTAssertEqual(
            SaveFormatRow.footnote(for: .heic, isModernFormatAvailable: true),
            SettingsStore.ImageFormat.heic.summary
        )
    }

    /// Issue #348's third defect: the row showed "AVIF" while `Exporter.effectiveFormat` wrote PNG,
    /// with nothing saying so. The footnote must name what a save actually produces — and must get
    /// that answer from `Exporter.effectiveFormat` itself rather than restating its rule, so the two
    /// cannot drift.
    func testFootnoteNamesTheEffectiveFormatWhenTheStoredOneIsLocked() {
        for stored in [SettingsStore.ImageFormat.avif, .heic] {
            let effective = Exporter.effectiveFormat(stored, isModernFormatAvailable: false)
            XCTAssertEqual(effective, .png, "precondition: the save path substitutes PNG here")
            let footnote = SaveFormatRow.footnote(for: stored, isModernFormatAvailable: false)
            XCTAssertNotEqual(footnote, stored.summary, "the row may not describe a format it won't write")
            XCTAssertTrue(
                footnote.contains(effective.displayName),
                "footnote must name what a save produces (\(effective.displayName)): \(footnote)"
            )
            XCTAssertTrue(
                footnote.contains(stored.displayName),
                "footnote must still name the stored choice, which comes back with Pro: \(footnote)"
            )
        }
    }
}

// MARK: - Launch at login

final class LaunchAtLoginRowTests: XCTestCase {

    /// The row as `launchAtLoginBinding` wires it: one piece of synced state, a getter derived from
    /// it, and a setter that is the only caller of the real registration API (stubbed here — see
    /// `LaunchAtLoginTests`, which must never touch this machine's real login items either).
    private struct RowModel {
        var state: LaunchAtLogin.State
        private(set) var setEnabledCalls: [Bool] = []

        /// The `Toggle`'s `isOn` getter.
        var isOn: Bool { LaunchAtLoginRow.isOn(state) }

        /// The `Toggle`'s setter — a user gesture, and nothing else, reaches this.
        mutating func userFlipped(_ enabled: Bool, systemThenReports: LaunchAtLogin.State) {
            setEnabledCalls.append(enabled)
            state = systemThenReports
        }

        /// `.onAppear` / `didBecomeActive`: assign the live status, unconditionally.
        mutating func sync(_ reported: LaunchAtLogin.State) {
            state = reported
        }
    }

    func testOnlyEnabledReadsAsOn() {
        XCTAssertTrue(LaunchAtLoginRow.isOn(.enabled))
        XCTAssertFalse(LaunchAtLoginRow.isOn(.disabled))
        // Registered but not approved means it will *not* run at login, so the switch must not
        // claim it will.
        XCTAssertFalse(LaunchAtLoginRow.isOn(.requiresApproval))
        XCTAssertFalse(LaunchAtLoginRow.isOn(.unavailable))
    }

    func testUnavailableIsTheOnlyStateTheSwitchCannotBeMovedIn() {
        XCTAssertTrue(LaunchAtLoginRow.isInteractive(.enabled))
        XCTAssertTrue(LaunchAtLoginRow.isInteractive(.disabled))
        XCTAssertTrue(LaunchAtLoginRow.isInteractive(.requiresApproval))
        XCTAssertFalse(LaunchAtLoginRow.isInteractive(.unavailable))
    }

    /// Issue #369: `.notFound` maps to `.disabled`, so the row stays interactive and the footnote
    /// is the ordinary opt-in line, not "not available right now".
    func testDisabledFromNotFoundIsInteractiveWithOptInFootnote() {
        XCTAssertTrue(LaunchAtLoginRow.isInteractive(.disabled))
        XCTAssertEqual(
            LaunchAtLoginRow.footnote(for: .disabled, errorMessage: nil),
            "Off by default — turn on to start ShotSumo automatically at login"
        )
    }

    func testSystemSettingsLinkOnlyAppearsForRequiresApproval() {
        XCTAssertTrue(LaunchAtLoginRow.showsSystemSettingsLink(.requiresApproval))
        XCTAssertFalse(LaunchAtLoginRow.showsSystemSettingsLink(.enabled))
        XCTAssertFalse(LaunchAtLoginRow.showsSystemSettingsLink(.disabled))
        XCTAssertFalse(LaunchAtLoginRow.showsSystemSettingsLink(.unavailable))
    }

    func testEachStateHasItsOwnFootnote() {
        let texts = [LaunchAtLogin.State.enabled, .disabled, .requiresApproval, .unavailable]
            .map { LaunchAtLoginRow.footnote(for: $0, errorMessage: nil) }
        XCTAssertEqual(Set(texts).count, texts.count, "every state says something different")
        XCTAssertTrue(texts.allSatisfy { !$0.isEmpty })
    }

    /// Issue #347's own requirement: a thrown `register()`/`unregister()` is surfaced, not
    /// swallowed — and it outranks the state-derived line, being the more specific thing to say
    /// right after the user hit it.
    func testAThrownErrorOutranksTheStateFootnote() {
        let message = "The operation couldn’t be completed."
        for state in [LaunchAtLogin.State.enabled, .disabled, .requiresApproval, .unavailable] {
            XCTAssertEqual(LaunchAtLoginRow.footnote(for: state, errorMessage: message), message)
        }
    }

    /// The failure mode the removed `isSyncingLaunchAtLoginFromSystem` flag had: two system-driven
    /// syncs with opposite deltas landing between SwiftUI update passes left the net `@State` value
    /// unchanged, so the `onChange` that was supposed to consume the armed flag never fired — and
    /// the *next* genuine user flip was swallowed by the stale guard.
    ///
    /// With the getter derived from the synced state and the setter reachable only by a gesture,
    /// there is no flag to strand: any number of syncs, in any order, leave the user's next flip
    /// intact.
    func testOppositeSyncsCannotSwallowTheNextUserFlip() {
        var row = RowModel(state: .disabled)
        row.sync(.enabled)
        row.sync(.disabled)
        XCTAssertFalse(row.isOn, "the switch shows what the system last reported")
        XCTAssertTrue(row.setEnabledCalls.isEmpty, "a sync never registers or unregisters anything")

        row.userFlipped(true, systemThenReports: .enabled)
        XCTAssertEqual(row.setEnabledCalls, [true], "the user's flip reaches the service")
        XCTAssertTrue(row.isOn)
    }

    /// A flip the system refuses (approval still pending) leaves the switch showing the truth
    /// rather than the user's intent, and does so through the ordinary sync — no revert assignment,
    /// so nothing can re-enter the setter.
    func testAFlipTheSystemDoesNotHonourLeavesTheSwitchOff() {
        var row = RowModel(state: .disabled)
        row.userFlipped(true, systemThenReports: .requiresApproval)
        XCTAssertEqual(row.setEnabledCalls, [true])
        XCTAssertFalse(row.isOn)
        XCTAssertTrue(LaunchAtLoginRow.showsSystemSettingsLink(row.state))
    }
}
