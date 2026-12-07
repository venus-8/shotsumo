# ShotSumo

## Why

ShotSumo is a lightweight macOS screenshot app with free functionality. It began as a
replacement for Lightshot after that tool was effectively abandoned. The aim was a minimal
app for the everyday annotation set — region selection, arrows, numbering, and erase — plus
convenient remappable hotkeys, and hands-on experience building this kind of tool for
multi-monitor setups.

A lightweight, native macOS menu-bar screenshot and annotation utility. It lives in the menu
bar, captures a screenshot, and drops you into a fast
annotation editor. Copy the result as a flattened PNG, or save it in your chosen format, at full
native resolution.

- Website: [heaven8.com/shotsumo](https://heaven8.com/shotsumo)
- Download: [Mac App Store](https://apps.apple.com/app/id6805872518)

## Features

- **Menu-bar app** — no dock icon, no window at launch. The status menu offers Capture (region),
  Capture Window, Capture Full Screen (one item per display when more than one is connected),
  Preferences…, and Quit.
- **Region capture** at full native pixel density. ShotSumo freezes the screen, dims it, and you
  drag out the region on the still — the size readout is in device pixels, so it matches the PNG
  you get. Esc, a right-click, or a click without a drag cancels; nothing happens.
- **Window capture** — the window under the cursor highlights, and a click captures it on its own,
  unoccluded and without its drop shadow.
- **Full-screen capture**, immediate (no selector), of the main display or a specific display.
- **Global hotkeys**, configurable in Preferences: region capture defaults to **⌘⇧9** (chosen to
  avoid colliding with the built-in macOS screenshot shortcuts); window and full-screen capture
  are unbound by default.
- **Annotation editor**: rectangle, ellipse, arrow, text, and a pixelate/blur tool for redacting a
  region, each with a colour picker. Drag to draw with a live preview. Undo/redo
  (⌘Z / ⌘⇧Z), zoom in/out/fit (⌘+ / ⌘− / ⌘0).
- **Text**: click on the capture and type where you clicked. A caption can be re-opened and edited,
  dragged elsewhere, and removed by clearing its text; ⌘↩ finishes it and Esc discards it. It is
  drawn with a contrasting outline so it stays readable over a dark terminal, a photo or a white
  document alike. The toolbar's size control picks the stroke width for the shape tools and the
  type size for this one.
- **Copy** (⌘C) — flattened PNG to the clipboard, full resolution, annotations baked in.
- **Save** (⌘S) — the first time, ShotSumo asks you to choose a folder in the standard system
  dialog; every save after that writes straight there with no dialog, as
  `ShotSumo_yyyy-MM-dd_HH-mm-ss.<ext>` in your chosen format (PNG, AVIF, or HEIC — AVIF by
  default), and optionally reveals the file in Finder. Change the folder or format any time in
  Preferences.
- **Preferences**: rebind any of the three hotkeys, choose the save folder and save format, toggle
  "reveal in Finder after save" and "close editor after copy".
- **No purchase gate.** Pixelate, Step, Spotlight and AVIF/HEIC save are part of this build.
  There is no paywall and no subscription check in the binary (issue #385).

Copy and save share a single full-resolution flatten pipeline, so exports always match what you
see in the editor and never lose resolution.

## Build

Requirements:

- macOS 27.
- Xcode 26 with the macOS SDK. Swift 6 language mode.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.

Run every command below from this directory, the one that contains `project.yml`. The Xcode
project is generated from `project.yml` — the `.xcodeproj` is not
committed, so generate it before a first build and regenerate it whenever source files are
added, removed, or renamed:

```sh
xcodegen generate
```

Automatic signing reads `DEVELOPMENT_TEAM` from `Config/Version.xcconfig`, which
`xcodegen generate` writes. The id is not stored in `project.yml`. Put your team id on
one line in `.signing-team` at the root of the git checkout, or export `DEVELOPMENT_TEAM`,
then generate again. A free Apple Personal Team is enough to build and run locally.
When `.signing-team` sits next to `project.yml`, it is gitignored.

Day-to-day development: open the project in Xcode and run the `ShotSumo` scheme (Debug, ⌘R).

```sh
open ShotSumo.xcodeproj
# select the ShotSumo scheme → Run
```

For a signed Release build from the console instead — e.g. to install a copy into
`/Applications` — build the `Release` configuration into a derived data directory outside the
repo (so it never ends up copied alongside the source) and copy the product out:

```sh
xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Release \
  -derivedDataPath ~/Library/Caches/ShotSumo/DerivedData build
cp -R ~/Library/Caches/ShotSumo/DerivedData/Build/Products/Release/ShotSumo.app /Applications/
```

A `Makefile` wraps the common commands; run `make help` to see all targets. The two you'll
actually use:

```sh
make local       # regenerate, signed Release build, install into /Applications and launch
make remove-app  # quit ShotSumo and delete /Applications/ShotSumo.app — what `local` uses to reinstall
```

`make remove` goes further: a full uninstall that also clears saved preferences (including the
chosen save folder) and resets the Screen Recording permission, so the next launch behaves like a
fresh install, permission prompt included. `local` calls `remove-app`, not `remove`, so a routine
rebuild never costs you that permission.

### Tests

There are three suites, and the difference between them is what they cost to run — not what they
cover.

```sh
make test     # unit suite (ShotSumoUnitTests) — run this on every change
make e2e      # UI suite (ShotSumoUITests) — on demand only, see the warning below
make soak     # memory soak (ShotSumoSoakTests) — on demand only, minutes to hours
```

`make test` is the routine check. It is a **hosted** unit target: the test bundle is loaded into a
real ShotSumo process, so it runs with the app's identity, entitlements and container and drives
the production types directly — `SettingsStore`, `CanvasView`'s annotation history, and
`EditorWindowController`'s export path (PNG to the pasteboard, PNG to the configured folder, and
the close-or-HUD behaviour each ends with). It takes about a second, needs no special permission,
and never touches your keyboard or mouse. A couple of small editor windows flash on screen while
the export tests run; nothing is made key, so focus stays where it was.

`make e2e` is different in kind. XCUITest drives another process's UI, which macOS gates behind a
**system automation grant only a human can give** — expect a permission prompt the first time, and
again whenever the runner's signing identity changes — and it **takes over the keyboard and mouse**
for the length of the run. So it holds only what genuinely needs a user acting on screen: the
editor appearing at the right size, and mouse-driven drawing with each tool. Run it deliberately,
not as part of a normal edit-build loop.

Those two are attached to the same scheme's test action, so a bare `xcodebuild test` runs *both* —
including the one that steals your input. `make test` and `make e2e` each pass `-only-testing:`
for exactly that reason; prefer them over calling `xcodebuild` directly.

#### The memory soak

`make soak` is the third kind: a long-running check that repeats what a real session does —
opening editors, drawing, undoing, exporting, typing captions — for minutes on end, sampling the
process's physical footprint around each loop and failing if it grew.

```sh
make soak                                        # 1 minute, split across the scenarios: a smoke run
make soak SOAK_MINUTES=30                        # a real soak
make soak SOAK_MINUTES=60 SOAK_GROWTH_LIMIT_MB=32
```

`SOAK_MINUTES` is the budget for the **whole run**, divided evenly between the scenarios;
`SOAK_GROWTH_LIMIT_MB` (64 by default) is how much each of them may grow after its warm-up. Every
scenario prints its numbers whether it passes or fails — grep the log for `[soak]`:

```
[soak] scenario=exportChurn warmUpIterations=20 measuredIterations=664 warmUpS=0.5 measuredS=14.5
[soak]   afterWarmUpMB=242.2 peakMB=242.2 finalMB=201.9 deltaMB=-40.3 mbPer1000Iterations=-60.69 limitMB=64 verdict=within
```

Run it before a release, and after changing anything that owns the lifetime of an editor window, a
capture or an export. Not in an edit-build loop: the default smoke run takes about a minute, a real
one takes as long as you give it, and while the export scenario runs your clipboard is being
overwritten several hundred times a second (it is captured and put back afterwards, like the unit
suite's).

It lives in a **separate scheme** (`ShotSumoSoak`), unlike the two suites above — which is what
stops a bare `xcodebuild test` from starting a half-hour run by accident. If a scenario fails, the
number in its table is the finding: raising `SOAK_GROWTH_LIMIT_MB` to make a red run green is
always the wrong response.

### StoreKit testing (not in the default build)

The default build does not compile StoreKit or the paywall (issue #385). The file and the
scheme reference below remain for a build that sets `PAID_SURFACE`. They do nothing in the
build `project.yml` produces.

`Resources/ShotSumo.storekit` describes the `ShotSumo Pro` subscription group, the
`app.shotsumo.pro.yearly` product, its $9.99 annual price and its 2-week free trial. With it
attached to the Run action, StoreKit serves those products locally — purchase, trial, restore,
renewal, expiry and refund can all be exercised with no paid Apple Developer account, no sandbox
tester and no network.

XcodeGen wires it up: `project.yml` sets `schemes.ShotSumo.run.storeKitConfiguration`, so
`xcodegen generate` emits a `StoreKitConfigurationFileReference` in the shared scheme and a plain
⌘R already runs against the local configuration. Nothing needs clicking. If you ever need to check
or change it by hand, it lives at **Product → Scheme → Edit Scheme… → Run → Options → StoreKit
Configuration**; setting it to *None* there runs against the real App Store instead.

While the app is running under Xcode, **Debug → StoreKit → Manage Transactions** is where you
inspect the transactions the local store has issued: approve or decline a pending (Ask to Buy)
purchase, refund one — which arrives as a revocation and drops the entitlement — and delete them all
to test a clean install. Renewal and expiry run on the configuration's own compressed time rate
(a setting of the `.storekit` file, editable in Xcode's StoreKit configuration editor), which is
what makes an annual subscription testable without waiting a year.

The tier itself can also be forced without any transaction, in **Debug builds only**:

```sh
P=~/Library/Containers/app.shotsumo/Data/Library/Preferences/app.shotsumo.plist
defaults write "$P" debugForceProTier pro    # force Pro
defaults write "$P" debugForceProTier free   # force Free
defaults delete "$P" debugForceProTier       # back to the real entitlement
```

See `Sources/Purchase/ProEntitlement.swift` — that override is compiled out of Release entirely.

### Screen Recording permission

The app captures your screen via macOS's own capture APIs, which require the Screen Recording
permission (System Settings › Privacy & Security › Screen & System Audio Recording). macOS ties
that grant to the app's code-signing identity, so an ad-hoc/unsigned build gets a new identity on
every rebuild and capture silently returns a blank image even though the toggle still looks
enabled — a **stable signing identity** (see above) is what keeps the grant valid across
rebuilds. The permission only takes effect after ShotSumo is relaunched, so grant it, then quit
and reopen the app. If capture ever returns blank again, reset and re-grant:

```sh
tccutil reset ScreenCapture app.shotsumo
```

## License

ShotSumo's source is available under the [PolyForm Noncommercial License 1.0.0](LICENSE). You
are free to use, modify, and share it for **noncommercial** purposes — including building it
yourself for personal use.

**Commercial use is reserved to the project owner.** No one else may sell ShotSumo or distribute
it commercially. The owner publishes the official commercial build (for example, on the Mac App
Store).

This is a *source-available* license, deliberately not an OSI open-source license (an OSI license
cannot restrict commercial use).

`SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0`

For a commercial license, contact the project owner via GitHub
([@denisitpro](https://github.com/denisitpro)).

Third-party components bundled with ShotSumo are listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

See [CONTRIBUTING.md](CONTRIBUTING.md) for how contributions are licensed.
