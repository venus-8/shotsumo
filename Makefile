# Convenience wrappers around the commands documented in README.md's "Build & run from scratch"
# and "Building from the command line" sections. These do not replace that documentation — see
# it for the full explanation of when to use each.

.DEFAULT_GOAL := help

# Where `make dmg` drops the finished disk image. Defaults to ~/Downloads so the artifact is
# where you'd look for any other downloaded DMG, instead of buried in a cache directory.
# Override per invocation: `make dmg DMG_OUT_DIR=/some/where`.
DMG_OUT_DIR ?= $(HOME)/Downloads

# Derived data for `local`, kept OUTSIDE the repo so a build never puts hundreds of MB into the
# source tree (`release`/`debug` pass no -derivedDataPath, so Xcode's own default — also outside
# the repo — applies). ~/Library/Caches survives reboots unlike $(TMPDIR). Override: `make local DERIVED_DIR=...`.
DERIVED_DIR ?= $(HOME)/Library/Caches/ShotSumo/DerivedData

# Where Xcode/storekitagent keeps the machine-wide StoreKit Testing session for this bundle id.
# `passlocal`/`storekit-session` below write into it directly; see the comment above those targets.
STOREKIT_SESSION_DIR ?= $(HOME)/Library/Caches/com.apple.storekitagent/Octane/app.shotsumo

# Same rationale for `dmg`'s own derived data + staging dir.
DMG_WORK_DIR ?= $(HOME)/Library/Caches/ShotSumo/dmg

# The .app `dmg` packages, inside that target's own derived data path.
DMG_APP := $(DMG_WORK_DIR)/DerivedData/Build/Products/Release/ShotSumo.app

# Used by `remove-app` to drop the stale Launch Services entry for a deleted .app — otherwise
# Spotlight/Launch Services can keep offering a "ShotSumo" that no longer exists until the
# database happens to rebuild on its own schedule. Present at this path on macOS 26.6.2; the
# step guards on the binary existing, so a future macOS that moves it skips the step instead of
# failing the build.
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: help setup generate debug release local passlocal remove-app remove run test e2e soak dmg \
	storekit-session storekit-session-off

help:
	@echo "Targets:"
	@echo "  setup      - one-time: if this clone has .githooks/, point git hooks at it so the"
	@echo "               Xcode project and Config/Version.xcconfig auto-refresh after pull/checkout/commit"
	@echo "  generate   - regenerate ShotSumo.xcodeproj from project.yml (xcodegen generate)"
	@echo "  debug      - unsigned Debug build; fast unsigned compile check only, not the day-to-day Run workflow"
	@echo "  release    - signed Release build (leaves the .app in DerivedData; does not install)"
	@echo "  local      - signed Release build, installed to /Applications and launched (one-step test)"
	@echo "               the purchase surface is not in this build (issue #385)"
	@echo "  passlocal  - same install as 'local', then writes a StoreKit testing session."
	@echo "               The default binary does not read it (issue #385)."
	@echo "  storekit-session     - install the fake StoreKit session on its own (no rebuild)"
	@echo "  storekit-session-off - remove the fake StoreKit session"
	@echo "  remove-app - quit ShotSumo and delete /Applications/ShotSumo.app only; what 'local' uses to reinstall"
	@echo "  remove     - full uninstall: remove-app plus all persisted user state and the Screen Recording grant,"
	@echo "               so the app can be tested as a first-time install (App Review's view) would see it"
	@echo "  dmg        - disabled by default (unnotarized DMG can't be distributed); DMG_ALLOW=1 to build anyway"
	@echo "  run        - open the project in Xcode; day-to-day dev workflow is Run (Debug) via ⌘R"
	@echo "  test       - fast unit suite (ShotSumoUnitTests); no automation grant, no focus steal — run this"
	@echo "  e2e        - regenerate + run the XCUITest UI suite; steals focus/mouse, run only when asked"
	@echo "  soak       - long-running memory soak (ShotSumoSoakTests); on demand only, minutes to hours"
	@echo "               make soak SOAK_MINUTES=30 SOAK_GROWTH_LIMIT_MB=64"

# Wire versioned hooks when this clone has `<git-toplevel>/.githooks`. A clone without that
# directory still builds: regenerate with `xcodegen generate` after pull or checkout.
setup:
	@hooks="$$(git rev-parse --show-toplevel)/.githooks"; \
	if [ -d "$$hooks" ]; then \
		git config core.hooksPath "$$hooks"; \
		echo "core.hooksPath -> .githooks (versioned git hooks active: post-merge/post-checkout/post-rewrite/post-commit auto-regenerate ShotSumo.xcodeproj and refresh Config/Version.xcconfig)"; \
	else \
		echo "no .githooks in this clone; run 'xcodegen generate' from this directory after pull or checkout"; \
	fi

generate:
	xcodegen generate

debug:
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Debug \
	  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO

# Signed targets pass -allowProvisioningUpdates so Xcode can replace a revoked development
# certificate in place instead of failing the build.
release:
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Release -allowProvisioningUpdates build

# One-step "build it and let me test it": signed Release build into DERIVED_DIR, then
# installed to /Applications and launched. Regenerates the project first to pick up newly
# added source files. Any already-running instance is replaced.
#
# Deliberately calls remove-app, NOT remove: a rebuild only needs the stale .app out of the way,
# not a full wipe. Wiping the Screen Recording TCC grant and the sandbox container on every
# `make local` would force a re-approval after every single rebuild — the grant tracks the
# signing identity, and losing it silently blanks capture.
# The default build does not compile the purchase surface (issue #385): PAID_SURFACE is
# unset in project.yml, and neither entitlements file carries network.client.

# Shared by `local` and `passlocal` below so the two can never drift: build, replace the stale
# install, copy the new one in. Everything after this is what tells the two apart.
define LOCAL_BUILD_AND_INSTALL
	mkdir -p $(DERIVED_DIR)
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Release \
	  -derivedDataPath $(DERIVED_DIR) -allowProvisioningUpdates build
	$(MAKE) remove-app
	cp -R $(DERIVED_DIR)/Build/Products/Release/ShotSumo.app /Applications/
endef

local: generate
	$(LOCAL_BUILD_AND_INSTALL)
	open /Applications/ShotSumo.app

# Same install as `local`, then a StoreKit testing session. The default binary does not
# compile PurchaseManager, so the session changes nothing the app does (issue #385).
# `storekitagent` keeps ONE session per bundle id, machine-wide, at $(STOREKIT_SESSION_DIR).
passlocal: generate
	$(LOCAL_BUILD_AND_INSTALL)
	$(MAKE) storekit-session
	open /Applications/ShotSumo.app

# App-only uninstall: quit + delete the installed copy, nothing else. This is the first half of
# `local` above and exists as its own target specifically so `local` can call it without pulling
# in the full wipe that `remove` does below.
remove-app:
	killall ShotSumo 2>/dev/null || true
	@if [ -x "$(LSREGISTER)" ] && [ -d /Applications/ShotSumo.app ]; then \
	  "$(LSREGISTER)" -u /Applications/ShotSumo.app; \
	fi
	@if [ -d /Applications/ShotSumo.app ]; then \
	  if rm -rf /Applications/ShotSumo.app; then \
	    echo "removed /Applications/ShotSumo.app"; \
	  else \
	    echo "error: cannot remove /Applications/ShotSumo.app (permission denied — often a root-owned App Store install)." >&2; \
	    echo "       sudo rm -rf /Applications/ShotSumo.app" >&2; \
	    exit 1; \
	  fi; \
	fi

# Full uninstall: remove-app plus every piece of persisted user state and the Screen Recording
# privacy grant, so the app can be exercised exactly as a first-time install would look to an App
# Review auditor. Every step below tolerates the thing already being gone — running this twice in
# a row must succeed silently, not fail partway through — and only ever touches user-visible
# install state, never build artifacts (~/Library/Caches/ShotSumo, DerivedData).
remove: remove-app
	@# The App Sandbox container is where a sandboxed app's real state lives: Preferences (the
	@# saved output-folder bookmark included), Application Support, Caches, Saved Application
	@# State and HTTPStorages are all *inside* it, not at their traditional top-level paths
	@# (~/Library/Containers/app.shotsumo/Data/Library). Deleting the container is most of the
	@# wipe in one step.
	@if [ -d "$(HOME)/Library/Containers/app.shotsumo" ]; then \
	  rm -rf "$(HOME)/Library/Containers/app.shotsumo"; \
	  echo "removed ~/Library/Containers/app.shotsumo"; \
	fi
	@# The XCUITest runner gets its own container under a distinct bundle id
	@# (app.shotsumo.uitests.xctrunner) — wipe it too so `make e2e` also starts from a clean slate
	@# instead of inheriting whatever the previous UI run left behind.
	@if [ -d "$(HOME)/Library/Containers/app.shotsumo.uitests.xctrunner" ]; then \
	  rm -rf "$(HOME)/Library/Containers/app.shotsumo.uitests.xctrunner"; \
	  echo "removed ~/Library/Containers/app.shotsumo.uitests.xctrunner"; \
	fi
	@# No App Group is configured today, but a group container is keyed by group id, not bundle
	@# id, so an app-only container wipe would not catch one if a future version added it. Sweep
	@# for it defensively; the glob is quoted only around the space in "Group Containers" so it
	@# still expands, and a no-match leaves the literal pattern, which `-e` then correctly treats
	@# as absent.
	@for d in "$(HOME)/Library/Group Containers/"*app.shotsumo*; do \
	  [ -e "$$d" ] && rm -rf "$$d" && echo "removed $$d"; \
	done; true
	@# Legacy/non-sandboxed leftover: nothing exists here today (confirmed via `find
	@# ~/Library/Preferences -iname "app.shotsumo*"`), but a pre-sandbox or ad-hoc-signed build
	@# (e.g. `make dmg DMG_ADHOC=1`) could still write a top-level plist instead of a container one.
	@if [ -f "$(HOME)/Library/Preferences/app.shotsumo.plist" ]; then \
	  rm -f "$(HOME)/Library/Preferences/app.shotsumo.plist"; \
	  echo "removed ~/Library/Preferences/app.shotsumo.plist"; \
	fi
	@# cfprefsd caches preferences in memory keyed by bundle id and can flush that cache straight
	@# back to disk on the app's next read — deleting only the plist file above is not enough to
	@# make the deletion stick. `defaults delete` clears the cached copy too. Safe to run even when
	@# nothing is cached (which is the common case here, since the real prefs live in the
	@# container removed above).
	@defaults delete app.shotsumo >/dev/null 2>&1 || true
	@# Saved window state, Caches and HTTPStorages for a *sandboxed* app all live inside the
	@# container already removed above; these top-level locations are only the pre-sandbox
	@# fallback, kept as a safety net for a non-sandboxed build.
	@if [ -e "$(HOME)/Library/Saved Application State/app.shotsumo.savedState" ]; then \
	  rm -rf "$(HOME)/Library/Saved Application State/app.shotsumo.savedState"; \
	  echo "removed ~/Library/Saved Application State/app.shotsumo.savedState"; \
	fi
	@if [ -e "$(HOME)/Library/Caches/app.shotsumo" ]; then \
	  rm -rf "$(HOME)/Library/Caches/app.shotsumo"; \
	  echo "removed ~/Library/Caches/app.shotsumo"; \
	fi
	@if [ -e "$(HOME)/Library/HTTPStorages/app.shotsumo" ]; then \
	  rm -rf "$(HOME)/Library/HTTPStorages/app.shotsumo"; \
	  echo "removed ~/Library/HTTPStorages/app.shotsumo"; \
	fi
	@# Reset the Screen Recording decision specifically — this is the grant that gates capture —
	@# then "All" as a catch-all for any other privacy service the app might ask for later (e.g. a
	@# future version requesting microphone access). `tccutil reset All <bundle-id>` is Apple's own
	@# documented form (see `man tccutil`'s example), not a guess. Both are no-ops, not errors,
	@# when no decision is on file for the bundle.
	@tccutil reset ScreenCapture app.shotsumo >/dev/null 2>&1 || true
	@tccutil reset All app.shotsumo >/dev/null 2>&1 || true
	@echo "wiped user state for app.shotsumo — next launch will ask for Screen Recording again"

# Installs the fake StoreKit purchase session `passlocal` above relies on, standalone — so it can
# be dropped onto an already-installed app without a rebuild (e.g. after `storekit-session-off`, or
# after the app was relaunched and lost it some other way). Copies Resources/ShotSumo.storekit
# verbatim and adds the one extra top-level key ("appName") storekitagent's own session files carry
# — verified by hand against a session Xcode wrote itself. Ends with `killall storekitagent` so the
# daemon re-reads the file on the app's next launch instead of serving a cached copy.
storekit-session:
	mkdir -p $(STOREKIT_SESSION_DIR)
	python3 -c "import json, pathlib; data = json.loads(pathlib.Path('Resources/ShotSumo.storekit').read_text()); data['appName'] = 'ShotSumo'; pathlib.Path('$(STOREKIT_SESSION_DIR)/Configuration.storekit').write_text(json.dumps(data, indent=2)); sub = data['subscriptionGroups'][0]['subscriptions'][0]; print('storekit session installed: price=' + sub['displayPrice'] + ' period=' + sub['recurringSubscriptionPeriod'] + ' intro=' + sub['introductoryOffer']['subscriptionPeriod'])"
	killall storekitagent 2>/dev/null || true

# Reverses `storekit-session`. The default binary does not consult the session (issue #385).
storekit-session-off:
	rm -rf $(STOREKIT_SESSION_DIR)
	killall storekitagent 2>/dev/null || true
	@echo "storekit session removed"

# Packages the Release build as a DMG (UDZO + /Applications symlink) into $(DMG_OUT_DIR),
# using its own derived data path (DMG_WORK_DIR) so `local`'s tree stays untouched.
#
# Default signing matches `local`: automatic signing with the team in Config/Version.xcconfig.
# An ad-hoc signature's designated requirement changes every build, breaking the Screen
# Recording grant silently. `DMG_ADHOC=1` is that ad-hoc signature — for inspection, not testing.
#
# Builds `clean`: a packaged artifact deserves a full build over incremental state.
#
# Disabled by default: development-signed (not a distribution certificate) and an unsigned
# disk image, so Gatekeeper refuses it on any other machine. `make local` is unaffected;
# re-enable via `make dmg DMG_ALLOW=1`.
dmg:
ifndef DMG_ALLOW
	@echo "make dmg is disabled: an unnotarized DMG cannot be distributed — Gatekeeper"
	@echo "refuses it on any machine that received the file (see README.md 'Building from the command line')."
	@echo "Day-to-day workflow is 'make local'. Re-enable with 'make dmg DMG_ALLOW=1'."
	@exit 1
else
	$(MAKE) generate
	rm -rf $(DMG_WORK_DIR)/staging
	mkdir -p $(DMG_WORK_DIR)
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Release \
	  -destination 'platform=macOS' -derivedDataPath $(DMG_WORK_DIR)/DerivedData \
	  $(if $(DMG_ADHOC),CODE_SIGNING_ALLOWED=NO,-allowProvisioningUpdates) clean build
	$(if $(DMG_ADHOC),codesign --force --deep --sign - "$(DMG_APP)",)
	codesign --verify --deep --strict --verbose=2 "$(DMG_APP)"
	mkdir -p $(DMG_WORK_DIR)/staging
	cp -R "$(DMG_APP)" $(DMG_WORK_DIR)/staging/
	ln -s /Applications $(DMG_WORK_DIR)/staging/Applications
	mkdir -p "$(DMG_OUT_DIR)"
	VERSION=$$(git describe --tags --abbrev=0 2>/dev/null || echo 0.0.0); \
	  hdiutil create -volname "ShotSumo" -srcfolder $(DMG_WORK_DIR)/staging -ov -format UDZO \
	    "$(DMG_OUT_DIR)/ShotSumo-$$VERSION.dmg"; \
	  echo "DMG: $(DMG_OUT_DIR)/ShotSumo-$$VERSION.dmg"
endif

run:
	# Day-to-day human workflow: open in Xcode, select the ShotSumo scheme, then Run (⌘R).
	open ShotSumo.xcodeproj

# In-process unit suite (issue #157) — the routine check. Hosted by the app itself, so it needs no
# system automation grant and never touches the keyboard or the mouse; run it on every change.
# `-only-testing` is not optional: the scheme's test action carries BOTH suites, so a bare
# `xcodebuild test` would drag the XCUITest one in behind it.
test: generate
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Debug \
	  -destination 'platform=macOS' -only-testing:ShotSumoUnitTests test

# The XCUITest suite steals focus/mouse and needs a system automation grant a human has to give —
# run only when explicitly requested, not as part of routine builds. Use `make test` for that.
e2e: generate
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumo -configuration Debug \
	  -destination 'platform=macOS' -only-testing:ShotSumoUITests test

# Long-running memory soak (issue #241). ON DEMAND ONLY: it runs for SOAK_MINUTES (default 1, a
# smoke run that proves the harness works and nothing else — a real soak is 30 or 60), it hammers
# the general pasteboard for the length of the export scenario, and it opens and closes a 5K editor
# window thousands of times. Run it before a release, or after touching anything that owns an
# editor, capture or export lifetime — not in an edit-build loop. Nothing else runs it: `make test`
# and CI never do, and neither can a bare `xcodebuild test`, because this suite is attached to a
# scheme of its own rather than to the `ShotSumo` scheme's test action (see project.yml).
#
# `TEST_RUNNER_`-prefixed settings are the documented way to get a variable into the process the
# tests actually run in: xcodebuild strips the prefix and puts the rest in that process's
# environment, which is where `SoakConfiguration` reads them from. Passing plain `SOAK_MINUTES=…` to
# xcodebuild would set a *build* setting and never reach the test host.
#
# Neither variable is given a default here on purpose — the defaults live in `SoakConfiguration`
# alone, so the two can never drift, and the run header printed at the top of the log says of each
# value whether it came from the environment or from that default.
SOAK_ENV = $(if $(SOAK_MINUTES),TEST_RUNNER_SOAK_MINUTES=$(SOAK_MINUTES)) \
	   $(if $(SOAK_GROWTH_LIMIT_MB),TEST_RUNNER_SOAK_GROWTH_LIMIT_MB=$(SOAK_GROWTH_LIMIT_MB))

soak: generate
	xcodebuild -project ShotSumo.xcodeproj -scheme ShotSumoSoak -configuration Debug \
	  -destination 'platform=macOS' -only-testing:ShotSumoSoakTests $(SOAK_ENV) test
