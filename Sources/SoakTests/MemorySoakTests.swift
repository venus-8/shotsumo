import AppKit
import XCTest

@testable import ShotSumo

/// The long-running memory soak (issue #241): every loop a real session repeats thousands of times
/// — open an editor, draw, undo, export, type a caption — run for minutes on end with the process
/// footprint sampled around it.
///
/// **Not part of `make test` and not part of CI.** It lives in its own target and its own scheme
/// (`ShotSumoSoak`) so that neither `make test` nor a bare `xcodebuild test` on the `ShotSumo`
/// scheme can pull it in. `make soak` is the entry point; `SOAK_MINUTES` is the whole run's budget,
/// split evenly across the scenarios in `SoakScenario`. See `SoakTestCase` for the measurement
/// protocol and `README.md` for when to run it.
///
/// **What a failure here means.** These scenarios all end each iteration where they started it: no
/// window is left open, no annotation is left committed, no file is left on disk. So growth is not
/// legitimate accumulation of user data — it is something the app allocated and did not give back.
/// The limit (`SOAK_GROWTH_LIMIT_MB`, 64 by default) is deliberately generous, and raising it to
/// make a red run green is the one response that is always wrong: the number in the table is the
/// finding.
///
/// **What is deliberately not measured**: the legitimate cost of a user who really does draw ten
/// thousand redactions and keeps them. That is data, and it is supposed to grow.
@MainActor
final class MemorySoakTests: SoakTestCase {

    /// A full 5K capture — 5120 × 2880 is a real 5K display's framebuffer, and the pixel count is
    /// most of what the editor and the mosaic renderer have to move around. The unit suite's
    /// fixtures are deliberately tiny (a `make test` run must be fast and must not put a big window
    /// on screen); a soak has the opposite requirement.
    private static let fullCaptureWidth = 5120
    private static let fullCaptureHeight = 2880

    private var defaults = DefaultsSnapshot()
    private var pasteboard = PasteboardSnapshot()
    /// Export target for the run, inside the app's own sandbox container — the same choice, for the
    /// same reason, as `EditorExportTests` (see `TestSupport.swift`).
    private var exportFolder: URL!

    override func setUp() async throws {
        continueAfterFailure = false

        exportFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotsumo-soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        // In-memory only, so the run never writes a security-scoped bookmark into the app's real
        // preferences that would dangle the moment this directory is deleted.
        SettingsStore.testOutputFolderOverride = exportFolder

        // Reveal-in-Finder is ON by default, and a soak that activated Finder once per export
        // would be unusable. Nothing on these paths reads it — the export scenario calls `Exporter`
        // directly rather than going through the editor — but it is one line of insurance against
        // that changing.
        defaults.set("revealInFinderAfterSave", false)
        defaults.set("saveFormat", SettingsStore.ImageFormat.png.rawValue)

        pasteboard.capture()
    }

    override func tearDown() async throws {
        SettingsStore.testOutputFolderOverride = nil
        defaults.restore()
        pasteboard.restore()
        try? FileManager.default.removeItem(at: exportFolder)
    }

    // MARK: - 1. Editor churn

    /// Open a real editor over a 5K capture, draw on it, close it — over and over.
    ///
    /// This is the scenario closest to what a person actually does all day, and the one with the
    /// most that can go wrong: an `NSWindow` and its backing store, an `NSToolbar` and its cached
    /// items, a `CanvasView` referencing the shared 59 MB `CGImage`, a magnification KVO observation, and the
    /// `onClose` callback that is supposed to break the last reference. The weak reference checked
    /// after each close is the direct assertion — a retain cycle anywhere in that graph shows up as
    /// a controller that never deallocates, before the footprint has moved far enough to notice.
    ///
    /// **Only the warm-up iterations order their window in, and that is a measured decision, not a
    /// shortcut.** Ordering a window in and closing it costs this process memory it never gets
    /// back, and the cost is AppKit's, not ShotSumo's. Measured on this machine at
    /// `SOAK_MINUTES=1`:
    ///
    ///   * this scenario, windows ordered in: **+2.0 MB per iteration** (+680 MB over 339), with
    ///     every controller deallocating (`undeallocatedAfterClose=0`);
    ///   * the identical scenario with the two `orderFront` lines removed: **flat**, −0.5 MB over
    ///     362 iterations;
    ///   * a control loop of a bare `NSWindow` — titled, ordered front, closed, with nothing of
    ///     this app's in it: **+0.39 MB per iteration** (+201 MB over 509);
    ///   * that control again with a 15-second settle before the final reading: identical, +201 MB.
    ///     None of it comes back.
    ///
    /// So a measured loop that ordered windows in would be asserting a bound on AppKit's per-window
    /// floor, and would fail on a perfectly healthy tree — which is worse than not asserting at all,
    /// because it trains the next person to raise the limit. The warm-up still orders its windows
    /// in, so the ordered-in path (backing store, laid-out title-bar toolbar, `windowWillClose`) is
    /// exercised and its per-iteration deallocation checked; the cost lands in the baseline where it
    /// belongs. The measured loop then builds, draws on and closes the same editor without the
    /// order-in, which is where this app's own allocations are.
    ///
    /// The ordered-in windows use `alphaValue = 0`, and are never made key: a soak that put a
    /// screen-sized editor up thousands of times would make the machine unusable for its whole run,
    /// and making one key would promote the app out of `.accessory` and grow a Dock icon (see
    /// `ActivationPolicy`).
    func testEditorChurn() throws {
        let image = try makeFixtureImage(width: Self.fullCaptureWidth, height: Self.fullCaptureHeight)
        let live = NSHashTable<EditorWindowController>.weakObjects()
        let closed = WeakRef<EditorWindowController>()
        var undeallocated = 0
        // Enough to pay AppKit's one-time costs — the toolbar's own bisected width measurement, the
        // first window's backing store, the font and image caches — and to exercise the ordered-in
        // path a few dozen times before anything is measured.
        let warmUp = 25

        try soak(
            .editorChurn,
            warmUpIterations: warmUp,
            sampleEvery: 10,
            // Ten times the runner's default: a window is the most deferred thing AppKit has, and
            // this is the only scenario that builds one per iteration. It matters even when `drain`
            // returned immediately, because `drain` short-circuits the moment its condition holds
            // and would otherwise let a whole loop run without the run loop turning once.
            pumpRunLoopSeconds: 0.01,
            notes: {
                [
                    "controllersAliveAtEnd": "\(live.allObjects.count)",
                    "undeallocatedAfterClose": "\(undeallocated)"
                ]
            },
            // Outside the iteration's autorelease pool, which is the only place this question can
            // be asked truthfully — see `SoakTestCase.soak`. AppKit also tears a window down on
            // later turns of the run loop, so the wait is on the condition, not on a fixed slice.
            afterIteration: { _ in
                if !self.drain(until: { closed.value == nil }) { undeallocated += 1 }
            }
        ) { index in
            let controller = EditorWindowController(image: image)
            closed.value = controller
            live.add(controller)
            if index < warmUp {
                controller.window?.alphaValue = 0
                controller.window?.orderFront(nil)
            }

            let canvas = try XCTUnwrap(
                Self.canvas(in: controller),
                "The editor should hold a CanvasView as its scroll view's document view"
            )
            // Two strokes, in the canvas's own pixel space (the fixture is 5120 × 2880).
            canvas.currentTool = .rectangle
            self.drag(on: canvas, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 1400, y: 900))
            canvas.currentTool = .arrow
            self.drag(on: canvas, from: CGPoint(x: 1600, y: 400), to: CGPoint(x: 2600, y: 1200))

            controller.close()
        }

        XCTAssertEqual(
            undeallocated, 0,
            "Every editor must deallocate after close(); a survivor is a retained window or a retain cycle"
        )
        XCTAssertEqual(
            live.allObjects.count, 0,
            "No EditorWindowController may outlive the loop"
        )
    }

    // MARK: - 2. Undo / mosaic churn

    /// One canvas, and a redaction drawn, rendered, undone, redone and undone again — forever.
    ///
    /// The expensive thing here is `MosaicCache`: committing a `BlurAnnotation` and rendering it
    /// pixelates its crop through Core Image and memoizes the result on the annotation
    /// (`AnnotationRenderer.drawBlur`). The rectangle moves every iteration, so every iteration
    /// computes a *new* mosaic rather than hitting the cache — which is the point. If dropping a
    /// blur out of the history did not release its mosaic, this loop would grow by roughly a
    /// megabyte per iteration and be unmissable.
    ///
    /// **The cycle deliberately returns to its starting state** (draw, undo, redo, undo → nothing
    /// committed), so anything left behind is a leak rather than user data. That also means the
    /// undo stack is net-flat per iteration: a commit pushes one group and the undo pops it again,
    /// so `levelsOfUndo = 100` is a bound this loop never has to reach. It is exercised anyway by
    /// the warm-up, which is sized past 100 commits so that nothing about that bound — or about
    /// Core Image's own one-time setup — is still being allocated for the first time when the
    /// baseline is sampled.
    ///
    /// The mosaic is forced through a 64 × 64 scratch context rather than a full
    /// `flatten(base:annotations:)`. The mosaic is computed at the *crop's* size regardless of what
    /// it is being drawn into, so the scratch context buys the same cache fill for none of the
    /// 59 MB recomposite — which lets this scenario run thousands of iterations in the budget
    /// instead of dozens. Export's own recomposite is scenario 3's job.
    func testUndoAndMosaicChurn() throws {
        let base = try makeFixtureImage(width: Self.fullCaptureWidth, height: Self.fullCaptureHeight)
        let (window, canvas) = makeOffscreenCanvas(over: base)
        defer { window.contentView = nil }
        canvas.currentTool = .blur
        // Hand-drawn undo groups, for the reason `CanvasHistoryTests.setUp` documents: these drags
        // never pass through `NSApplication`, so the automatic per-event grouping never closes and
        // every commit would fold into one group.
        canvas.undoManager?.groupsByEvent = false

        let scratch = try XCTUnwrap(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            "Failed to allocate the scratch context the mosaic is forced through"
        )

        try soak(.undoAndMosaicChurn, warmUpIterations: 150, sampleEvery: 50) { index in
            // A different rectangle every iteration — two coprime strides, so the pattern does not
            // repeat for 851 iterations and the mosaic cache is genuinely missed each time.
            let origin = CGPoint(
                x: 200 + CGFloat(index % 37) * 100,
                y: 200 + CGFloat(index % 23) * 80
            )
            let corner = CGPoint(x: origin.x + 640, y: origin.y + 360)
            drag(on: canvas, from: origin, to: corner, grouped: true)

            let snapshot = canvas.exportSnapshot
            if index == 0 {
                // Fixture sanity check, once: if the drag stopped producing a blur, every iteration
                // below would render nothing and the scenario would pass by measuring an empty loop.
                XCTAssertEqual(
                    snapshot.annotations.count, 1,
                    "A drag with the blur tool should commit exactly one BlurAnnotation"
                )
            }
            AnnotationRenderer.render(snapshot.annotations, in: scratch, base: snapshot.base)

            canvas.performUndo()
            canvas.performRedo()
            canvas.performUndo()
        }

        XCTAssertEqual(
            canvas.exportSnapshot.annotations.count, 0,
            "The cycle must end with nothing committed, or the loop was measuring accumulation"
        )
    }

    // MARK: - 3. Export churn

    /// Flatten, encode, write, delete — and separately, flatten and copy onto the pasteboard.
    ///
    /// The two halves of the export path are the app's biggest single allocations: a full-resolution
    /// recomposite into a fresh bitmap context, and an ImageIO encode of the result. Both are
    /// supposed to be transient, and neither goes through the Swift allocator, so a `CGImage` that
    /// is never released here is invisible to everything except a footprint reading.
    ///
    /// 1920 × 1200 rather than the 5K fixture the other scenarios use: a PNG encode of a 5K frame
    /// takes long enough that a whole budget would buy a few dozen iterations, and a soak needs
    /// thousands. The allocation *shape* is what is under test, not the pixel count.
    ///
    /// The pasteboard is the user's real clipboard — `Exporter.copyToPasteboard` targets
    /// `NSPasteboard.general`, which *is* the feature — so it is captured in `setUp` and put back in
    /// `tearDown`, exactly as `EditorExportTests` does. During the run the clipboard really is being
    /// overwritten; that is one of the reasons this suite is on-demand only.
    func testExportChurn() throws {
        let base = try makeFixtureImage(width: 1920, height: 1200)
        let (window, canvas) = makeOffscreenCanvas(over: base)
        defer { window.contentView = nil }

        // A realistic annotation set, built once through the same drag seam the editor uses, then
        // snapshotted. Includes a blur, so every iteration re-blits a cached mosaic the way a real
        // export does.
        canvas.currentTool = .rectangle
        drag(on: canvas, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        canvas.currentTool = .arrow
        drag(on: canvas, from: CGPoint(x: 800, y: 200), to: CGPoint(x: 1500, y: 900))
        canvas.currentTool = .blur
        drag(on: canvas, from: CGPoint(x: 200, y: 600), to: CGPoint(x: 900, y: 1000))
        let snapshot = canvas.exportSnapshot
        XCTAssertEqual(snapshot.annotations.count, 3, "Fixture sanity check: three committed annotations")

        var filesLeftBehind = 0

        try soak(
            .exportChurn,
            warmUpIterations: 20,
            sampleEvery: 25,
            notes: { ["filesLeftBehind": "\(filesLeftBehind)"] }
        ) { _ in
            let flat = try XCTUnwrap(
                flatten(base: snapshot.base, annotations: snapshot.annotations),
                "The flatten pipeline returned no image"
            )

            // Through the override rather than a captured local, so the resolution `SettingsStore`
            // performs at the point of every save is on the loop too.
            let folder = try XCTUnwrap(
                SettingsStore.outputFolder,
                "testOutputFolderOverride should resolve for the length of the run"
            )
            let written = try XCTUnwrap(
                Exporter.save(flat, to: folder, scale: 2, format: .png),
                "Exporter.save wrote nothing"
            )
            do {
                try FileManager.default.removeItem(at: written)
            } catch {
                filesLeftBehind += 1
            }

            // `Exporter.copyToPasteboard` itself is `async` (issue #247), and this loop body has to
            // stay synchronous — see `soak`'s own doc comment on `iteration` for why an
            // `autoreleasepool` cannot wrap an `await`. This churns the same two AppKit calls that
            // function's main-actor half makes; it is exercised directly, on the main thread this
            // whole test class runs on, rather than routed through the async entry point.
            let pngData = try XCTUnwrap(
                Exporter.encodedData(from: flat, format: .png, scale: 2),
                "PNG encode for the pasteboard failed"
            )
            NSPasteboard.general.clearContents()
            XCTAssertTrue(
                NSPasteboard.general.setData(pngData, forType: .png),
                "Pasteboard write failed"
            )
        }

        XCTAssertEqual(filesLeftBehind, 0, "Every export written by the loop must have been deleted again")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: exportFolder.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "The export folder should be empty at the end: \(leftovers)")
    }

    // MARK: - 4. Text-session churn

    /// Open a caption, type into it, commit it, undo it — repeatedly.
    ///
    /// `CanvasTextEditor` is the one place in the app that builds a TextKit stack by hand and
    /// overrides `undoManager` with one of its own (see its header), and it is a real `NSView`
    /// subview added to and removed from the canvas on every session. Those are the classic
    /// ingredients of a view that never dies: an undo manager holding its target, a layout manager
    /// holding its text storage holding it back, or a window still calling it the first responder.
    /// So the assertion is not really about megabytes — it is the weak reference after each commit.
    ///
    /// **Every `allObjects` read in this scenario is wrapped in an `autoreleasepool`, and that is
    /// load-bearing rather than tidy** (issue #241). `NSHashTable.allObjects` returns an
    /// *autoreleased array of strong references* to everything currently alive. `SoakTestCase`
    /// calls `afterIteration` — and `drain`'s condition — outside its per-iteration pool, so an
    /// unpooled read lands in the enclosing test method's pool, which does not pop until the method
    /// returns. Each such read therefore pins every field alive at that instant for the whole rest
    /// of the run.
    ///
    /// That is not a hypothetical: this scenario reported 994 of 1705 fields "leaked", linearly
    /// accumulating, reproducible at four iteration counts, at ~22 KB apiece — a textbook leak
    /// signature — and all of it was the peak sampler below reading `live.allObjects` every 100
    /// iterations without a pool. Seventeen samples across the run, about sixty fields alive at
    /// each, pins about a thousand: 1021 measured against 1020 predicted. The identical loop with
    /// the sample pooled leaves 63 of 700 alive, which is the same figure as the loop with no
    /// sampling at all (63) and as a bare `NSTextView` given the same treatment (78).
    ///
    /// The residue that remains is AppKit's, not ours, and it is the deferral the comment at the
    /// foot of this method describes. So: read a weak table inside a pool, or measure your own
    /// instrument instead of the app.
    func testTextSessionChurn() throws {
        let base = try makeFixtureImage(width: 1600, height: 1000)
        let (window, canvas) = makeOffscreenCanvas(over: base)
        defer { window.contentView = nil }
        canvas.currentTool = .text
        canvas.undoManager?.groupsByEvent = false

        let live = NSHashTable<CanvasTextEditor>.weakObjects()
        var peakAlive = 0

        try soak(
            .textSessionChurn,
            warmUpIterations: 30,
            sampleEvery: 25,
            // A turn of the run loop per iteration, so AppKit's own deferred cleanup happens at all
            // — and so the caret blink timer described below actually gets to fire.
            pumpRunLoopSeconds: 0.005,
            notes: {
                autoreleasepool {
                    ["fieldsAliveAtEnd": "\(live.allObjects.count)", "peakFieldsAlive": "\(peakAlive)"]
                }
            },
            // Sampled rather than checked every iteration: `allObjects` builds an array, which at
            // several thousand iterations would cost more than the thing being measured — and
            // pooled, because that array holds every field it counts (see the header).
            afterIteration: { index in
                if index % 100 == 0 {
                    autoreleasepool { peakAlive = max(peakAlive, live.allObjects.count) }
                }
            }
        ) { index in
            let point = CGPoint(
                x: 120 + CGFloat(index % 17) * 70,
                y: 120 + CGFloat(index % 11) * 70
            )
            canvas.undoManager?.beginUndoGrouping()
            let field = try self.openField(on: canvas, at: point)
            live.add(field)
            // `insertText` rather than assigning `string`: it is the path a keystroke takes, and it
            // is the one that drives layout on every character.
            field.insertText("Soak \(index)", replacementRange: NSRange(location: 0, length: 0))
            canvas.commitTextSession()
            canvas.undoManager?.endUndoGrouping()
            // Back to an empty canvas, so nothing accumulates legitimately and any growth is a
            // leak. Must come after the group is closed — `UndoManager` refuses to undo while a
            // group is open.
            canvas.performUndo()
        }

        // The assertion is non-accumulation, not per-iteration deallocation, and the difference is
        // a measured one. A committed field survives its commit by about half a second — the length
        // of `NSTextView`'s insertion-point blink period, whose timer holds the view until it next
        // fires. Waiting for each field to die before starting the next session was tried first and
        // capped the loop at two iterations a second, which is not a soak. Letting the sessions run
        // at full speed and asking instead how many are ever alive at once answers the question that
        // matters — a field that is retained rather than merely deferred accumulates, and thousands
        // of them cannot hide behind a blink timer.
        //
        // The pool inside the condition is the same trap the header describes: `drain` evaluates it
        // outside any pool of its own, so an unpooled `allObjects` here would pin the very fields it
        // is waiting on and the drain could never converge.
        let settled = drain(timeout: 5) { autoreleasepool { live.allObjects.isEmpty } }
        let stillAlive = autoreleasepool { live.allObjects.count }
        XCTAssertTrue(
            settled,
            "Every CanvasTextEditor must die once its session is committed; \(stillAlive) outlived the loop"
        )
        XCTAssertLessThan(
            peakAlive, 100,
            "Text fields are accumulating rather than being deferred: \(peakAlive) alive at once"
        )
        XCTAssertEqual(
            canvas.exportSnapshot.annotations.count, 0,
            "The cycle must end with nothing committed"
        )
    }

    // MARK: - 5. Preferences / paywall window churn — not soakable as the app stands

    /// Neither window in this family can be opened and closed on a loop from a hosted test without
    /// taking the machine over, which is why there is no scenario here and no time budgeted for one.
    ///
    /// **Preferences** is a SwiftUI `Settings` scene (`ShotSumoApp`). SwiftUI owns its window
    /// entirely — there is no controller to construct, and the only documented way to open it is
    /// the `showSettingsWindow:` action, which activates the app. A soak of it would be a soak of
    /// SwiftUI's window cache, not of anything in this repo.
    ///
    /// **The paywall** does have a real, testable seam — `PaywallPresenter.present()` /
    /// `dismiss()`, and the presenter's own bookkeeping (a static window reference and a
    /// `willCloseNotification` observer) is exactly the shape that leaks. But `present()`
    /// unconditionally calls `NSApp.activate(ignoringOtherApps: true)` and
    /// `makeKeyAndOrderFront(nil)`, deliberately: it is the window that explains why a capture just
    /// refused to run, so it *must* come to the front. Looping it would yank focus away from
    /// whatever the person running the soak is doing, once per iteration, for the length of the run
    /// — which no unattended test may do. Every other scenario in this file is careful never to
    /// make a window key for the same reason.
    ///
    /// The seam that would make it soakable is a presentation path that does not activate — either
    /// a `present(activating:)` parameter, or splitting the window construction out of the
    /// activation so a test can build and tear down the window without the front-most trip. That is
    /// a production change, so it is named here rather than made.
    func testPreferencesAndPaywallChurn() throws {
        throw XCTSkip("""
            Not soakable without stealing focus: Preferences is a SwiftUI-owned Settings scene with \
            no constructible controller, and PaywallPresenter.present() unconditionally activates \
            the app and makes its window key. Needs a non-activating presentation seam first — see \
            this test's doc comment.
            """)
    }

    // MARK: - 6. Overlay churn — off by default, and not implemented

    /// The selection overlay is the one capture-side allocation loop worth soaking: a borderless
    /// `.screenSaver`-level window per display, each holding a frozen full-display `CGImage`, built
    /// and torn down on every single capture.
    ///
    /// **The injection seam exists.** `SelectionOverlayController.run(mode:screens:candidates:log:)`
    /// takes its `[FrozenScreen]` as a parameter, and `FrozenScreen`/`ScreenGeometry` are plain
    /// internal structs with memberwise initialisers — so a synthetic display and a synthetic frozen
    /// image can be handed to it with no production change at all. A cancel is reachable too:
    /// the overlay windows are findable as `SelectionOverlayWindow` in `NSApp.windows`, and their
    /// `SelectionOverlayView` handles Esc in `keyDown(with:)`, which a test can call directly the
    /// way the other suites call `mouseDown(with:)`.
    ///
    /// **It is still not implemented, and the reason is verification, not API.** `present()` calls
    /// `NSApp.activate(ignoringOtherApps: true)`, makes an overlay key, and pushes a crosshair
    /// cursor — so the loop takes over the screen and the focus for its whole budget. That cannot be
    /// run on the machine this suite was written on without disrupting its owner, which means the
    /// cancel path above would ship unverified; and an unverified cancel in *this* particular loop
    /// fails badly — a `.screenSaver`-level opaque window that never gets its Esc leaves the machine
    /// behind a black screen with no way out.
    ///
    /// So it is written down rather than guessed at. Implementing it needs one deliberate,
    /// attended run to prove the cancel, and is better paired with a `SelectionOverlayController`
    /// that can be presented without activating (the same seam scenario 5 above wants).
    func testOverlayChurn() throws {
        throw XCTSkip("""
            Not implemented: the overlay can be fed synthetic FrozenScreens and cancelled by calling \
            SelectionOverlayView.keyDown directly, but presenting it takes over the screen and the \
            keyboard, so the cancel path cannot be verified unattended — and an unverified cancel \
            leaves a full-screen overlay with no way out. See this test's doc comment.
            """)
    }

    // MARK: - Helpers

    /// A canvas over `base` in a borderless window that is never ordered in and never made key.
    ///
    /// The window exists only so `CanvasView.mouseDown` has a window coordinate space to unwind
    /// (`convert(_:from: nil)`); a borderless one means its content view covers the whole frame, so
    /// there is no title-bar offset in the conversion. Same construction, and the same reasoning, as
    /// `CanvasHistoryTests.setUp`. `backingScaleFactor: 1.0` makes view points and image pixels the
    /// same numbers, so the drag coordinates in each scenario can be read at face value.
    private func makeOffscreenCanvas(over base: CGImage) -> (NSWindow, CanvasView) {
        let canvas = CanvasView(image: base, backingScaleFactor: 1.0)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: canvas.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas
        return (window, canvas)
    }

    /// The editor's canvas, found through the view tree because `EditorWindowController.canvas` is
    /// private — the same way `EditorExportTests` finds the HUD. A recursive search rather than a
    /// walk down a hard-coded container → scroll view → document view path, so it survives a change
    /// to the editor's view hierarchy instead of silently returning `nil`.
    private static func canvas(in controller: EditorWindowController) -> CanvasView? {
        guard let root = controller.window?.contentView else { return nil }
        func find(_ view: NSView) -> CanvasView? {
            if let canvas = view as? CanvasView { return canvas }
            if let scroll = view as? NSScrollView, let document = scroll.documentView as? CanvasView {
                return document
            }
            for subview in view.subviews {
                if let found = find(subview) { return found }
            }
            return nil
        }
        return find(root)
    }

    /// A complete press-drag-release delivered straight to the view's `NSResponder` methods, in the
    /// canvas's own coordinates.
    ///
    /// Calling the handlers directly is what keeps this synchronous — no event queue, no cursor
    /// moved, nothing for the window server to arbitrate — which is what lets an iteration fit
    /// inside an `autoreleasepool`. `grouped` draws the undo-group boundary AppKit would have drawn
    /// on a real event, and is needed only by the scenarios that then undo (see
    /// `CanvasHistoryTests.setUp` for the full account).
    private func drag(on canvas: CanvasView, from start: CGPoint, to end: CGPoint, grouped: Bool = false) {
        if grouped { canvas.undoManager?.beginUndoGrouping() }
        defer { if grouped { canvas.undoManager?.endUndoGrouping() } }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start, on: canvas))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, on: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end, on: canvas))
    }

    /// A click with the text tool, and the field it opens — the same seam `CanvasTextEditorTests`
    /// and `TextAnnotationTests` drive a session through. Press and release land on the same point,
    /// which is below the drag threshold and so reads as "start typing here".
    private func openField(on canvas: CanvasView, at point: CGPoint) throws -> CanvasTextEditor {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, on: canvas))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, on: canvas))
        return try XCTUnwrap(
            canvas.subviews.compactMap { $0 as? CanvasTextEditor }.first,
            "A click with the text tool should have opened a field"
        )
    }

    /// `NSEvent.location` is in the *window's* base coordinate system, which is what
    /// `CanvasView` unwinds with `convert(_:from: nil)` — so a canvas-space point is converted on
    /// the way in. That conversion is what lets the editor scenario (canvas inside a scroll view
    /// inside a titled window) and the bare-canvas scenarios share one helper.
    ///
    /// Force-unwrapped: `NSEvent.mouseEvent` returns `nil` only for a non-mouse event type, and
    /// every call site passes a mouse type literal.
    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, on canvas: CanvasView) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: canvas.convert(point, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: canvas.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )!
    }
}
