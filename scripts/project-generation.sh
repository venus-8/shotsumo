#!/usr/bin/env bash
# scripts/project-generation.sh — keeps the xcodegen-generated project honest, so that a plain
# Xcode UI archive (Product -> Archive -> Organizer -> Distribute) produces a correct,
# uploadable artifact WITHOUT any command-line incantation.
#
# A stale generated project can ship a wrong build setting, because xcodegen keeps building a
# project generated from a different project.yml than the one on disk. `repo_root` is the
# directory that contains `project.yml` (the parent of `scripts/`). `check` also enforces the
# PAID_SURFACE / pre-2.0 tag guard that used to live inline in the "Stamp Info.plist from git"
# build phase.
#
# Four subcommands, one lifecycle:
#
#   xcconfig   run by `options.preGenCommand` in project.yml, AND directly by the versioned git
#              hooks' (`.githooks/`, repo root) fresh-project.yml path, since the build number it
#              writes (the commit count) drifts on every commit/merge regardless of whether
#              project.yml changed. Derives MARKETING_VERSION / CURRENT_PROJECT_VERSION from git
#              and writes them into Config/Version.xcconfig, plus DEVELOPMENT_TEAM when
#              <git-toplevel>/.signing-team or $DEVELOPMENT_TEAM is set. The generated project
#              references that file as its base configuration. This is what makes a bare `xcodegen generate`
#              + Xcode Archive produce the right CFBundleShortVersionString / CFBundleVersion with
#              no override. A no-op (no rewrite, no output) when the values wouldn't change.
#
#   stamp      run by `options.postGenCommand` in project.yml.
#              Records TWO hashes, one per line: the sha256 of project.yml itself, and a sha256 of
#              the SORTED SET OF RELATIVE PATHS found under each directory-glob `sources:` root
#              (never file contents — see `source_set_digest` below). project.yml's own text can be
#              unchanged while xcodegen's directory glob still resolves to a different file list —
#              adding, removing, or renaming a source file under a globbed root does exactly that —
#              so the spec hash alone cannot catch it.
#
#   check      run by the "Verify Generated Project" build phase (first phase of the `ShotSumo`
#              target).
#              Fails the build — with an Xcode-parseable `error:` line — when the stamp does not
#              match the project.yml on disk, i.e. when the open project is stale. It deliberately
#              does NOT regenerate and continue: by the time a script phase runs, Xcode has already
#              read every build setting out of the stale project, so a silent repair would still
#              build with the wrong settings. Its only job is to STOP a wrong build. It also
#              enforces the PAID_SURFACE pre-2.0 guard (see cmd_check below).
#
#   stale      quiet yes/no (exit 0 = stale, 1 = fresh), no output. Run by the versioned git hooks
#              (repo-root `.githooks/`) after `git pull`/`merge`/`checkout`/`rebase`, so they can
#              decide whether to run `xcodegen generate` on the owner's behalf. Shares the exact
#              same staleness test as `check` (the `is_stale` function below) — one definition of
#              "stale", never a second one that could disagree with the build-phase guard.
#
# Version values must be REAL BUILD SETTINGS. A post-build `PlistBuddy` patch of
# CFBundleShortVersionString / CFBundleVersion is forbidden: it
# modifies the bundle after code signing and invalidates the signature. An xcconfig is read by
# Xcode while it generates the Info.plist, so the bundle is correct the first time and is never
# touched after signing. `GitRevision` is NOT handled here — it is a per-build dynamic value (it
# must reflect a dirty working tree even between generates) and stays in the "Stamp Info.plist from
# git" preBuildScripts phase in project.yml, which runs on every build, not just every generate.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
spec_path="$repo_root/project.yml"
config_dir="$repo_root/Config"
xcconfig_path="$config_dir/Version.xcconfig"
stamp_path="$config_dir/.generated-from"

# Used only when git cannot answer (no repo, no tag, shallow clone without history). Deliberately
# obviously-wrong rather than plausible: a silent "1.0.0" would look correct in an archive that in
# fact has no tag behind it, while 0.0.0 / 1 are caught by App Store Connect. Never "fix" these to
# look nicer.
fallback_marketing_version="0.0.0"
fallback_build_number="1"

spec_hash() {
    shasum -a 256 "$spec_path" | awk '{ print $1 }'
}

# Reads project.yml and emits one line per directory-glob `sources:` entry across every target:
# "<path>\t<pipe-separated excludes, or empty>". A `type: file` entry (a single explicit file) is
# skipped — its path is spelled out in project.yml's own text, so spec_hash() already covers it;
# only a directory root is resolved against the filesystem by xcodegen, which is the part
# spec_hash() cannot see.
#
# Deliberately derived from project.yml rather than a hardcoded root list, so a new target or
# source directory is picked up automatically. This script has no YAML parser available and adding
# one (yq/python) would be a new dependency, so it is a small state-machine reading project.yml's
# own indentation — good enough for this file's fixed, hand-maintained shape (2-space steps:
# `sources:` at N, each `- path:` at N+2, that entry's own `excludes:`/`type:` at N+4, each exclude
# item at N+6).
project_source_roots() {
    awk '
        function emit() {
            if (cur_path != "" && cur_is_file == 0) {
                excl = ""
                for (i = 1; i <= n_excl; i++) {
                    excl = excl (i > 1 ? "|" : "") excl_arr[i]
                }
                print cur_path "\t" excl
            }
            cur_path = ""
            cur_is_file = 0
            n_excl = 0
        }
        BEGIN {
            in_sources = 0
            sources_indent = -1
            entry_indent = -1
            in_excludes = 0
            excl_indent = -1
        }
        {
            line = $0
            match(line, /^ */)
            indent = RLENGTH
            trimmed = line
            sub(/^ */, "", trimmed)
            sub(/[ ]*$/, "", trimmed)
            if (trimmed == "" || trimmed ~ /^#/) next

            if (in_sources && indent <= sources_indent) {
                emit()
                in_sources = 0
                in_excludes = 0
            }

            if (trimmed == "sources:") {
                emit()
                in_sources = 1
                sources_indent = indent
                entry_indent = -1
                in_excludes = 0
                next
            }

            if (!in_sources) next

            if (trimmed ~ /^- path:/) {
                emit()
                path = trimmed
                sub(/^- path:[ ]*/, "", path)
                gsub(/"/, "", path)
                cur_path = path
                cur_is_file = 0
                n_excl = 0
                entry_indent = indent
                in_excludes = 0
                next
            }

            if (cur_path == "" || indent <= entry_indent) next

            if (trimmed == "excludes:") {
                in_excludes = 1
                excl_indent = indent
                next
            }

            if (in_excludes) {
                if (indent > excl_indent && trimmed ~ /^- /) {
                    e = trimmed
                    sub(/^- /, "", e)
                    gsub(/"/, "", e)
                    n_excl++
                    excl_arr[n_excl] = e
                    next
                } else {
                    in_excludes = 0
                }
            }

            if (trimmed ~ /^type:[ ]*file/) {
                cur_is_file = 1
                next
            }
        }
        END { emit() }
    ' "$spec_path"
}

# sha256 of the SORTED SET OF RELATIVE PATHS present under every directory-glob source root right
# now — never file contents, so editing a tracked file's text never changes this digest, only
# adding, removing, or renaming a file under a globbed root does. Ignores `.git`, `DerivedData`,
# `.build` and `.DS_Store` (not project inputs) plus whatever each root's own `excludes:` in
# project.yml names. One `find` over every root, no per-file subprocess, so this stays cheap enough
# for a build phase and a git hook.
source_set_digest() {
    local roots=() exclude_paths_file entries root excludes ex
    exclude_paths_file="$(mktemp)"
    # NOT a `trap ... RETURN`: bash's RETURN trap is not scoped to this one call — once set, it
    # fires again on every later function return in the same script, and by then this function's
    # own locals are gone. Clean up by hand at both exit points below instead.

    entries="$(project_source_roots)"
    while IFS=$'\t' read -r root excludes; do
        [ -n "$root" ] || continue
        roots+=("$repo_root/$root")
        if [ -n "$excludes" ]; then
            set -f
            local old_ifs="$IFS"
            IFS='|'
            for ex in $excludes; do
                printf '%s\n' "$repo_root/$root/$ex" >> "$exclude_paths_file"
            done
            IFS="$old_ifs"
            set +f
        fi
    done <<< "$entries"

    if [ "${#roots[@]}" -eq 0 ]; then
        # A constant hash here would be a silent failure: if project_source_roots() ever stops
        # matching (e.g. project.yml's indentation changed and broke the awk parser),
        # source_set_digest() would always return the same hash, making it equal to any previously
        # stamped hash, so is_stale() would never detect added/removed files. Fail loudly instead
        # so xcodegen generate is not skipped.
        echo "project-generation: error: could not resolve any \`sources:\` roots from project.yml — cannot compute source-file digest to verify the generated project" >&2
        rm -f "$exclude_paths_file"
        return 1
    fi

    # `|| true` at the very end: with pipefail, `grep -v` legitimately exits 1 if it filters out
    # every line (all resolved paths happened to be excluded) — the hash of that empty list has
    # already been computed and printed by the time that happens, so only the spurious non-zero
    # exit needs swallowing, never the output.
    find "${roots[@]}" -type f \
        ! -name '.DS_Store' \
        ! -path '*/.git/*' \
        ! -path '*/DerivedData/*' \
        ! -path '*/.build/*' \
        2>/dev/null \
        | grep -v -F -x -f "$exclude_paths_file" \
        | sed "s|^$repo_root/||" \
        | sort \
        | shasum -a 256 | awk '{ print $1 }' \
        || true
    rm -f "$exclude_paths_file"
}

# MARKETING_VERSION — the release version, from the newest reachable tag. ShotSumo's tags never
# carry a leading "v" (see `git tag`), so no stripping is needed here, unlike the old preBuildScript
# this replaces which defensively handled one.
git_marketing_version() {
    git -C "$repo_root" describe --tags --abbrev=0 2>/dev/null || true
}

# CURRENT_PROJECT_VERSION — the build number. Commit count is monotonic and needs no bookkeeping;
# App Store Connect rejects a re-upload whose build number is not strictly higher than the last
# accepted one for the same version string.
git_build_number() {
    git -C "$repo_root" rev-list --count HEAD 2>/dev/null || true
}

# Read a key back out of the generated xcconfig (empty if absent).
xcconfig_get() {
    [ -f "$xcconfig_path" ] || return 0
    sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" "$xcconfig_path" | head -n1
}

# Apple team id for DEVELOPMENT_TEAM. Empty when this clone has none.
# $DEVELOPMENT_TEAM wins; otherwise one line in <git-toplevel>/.signing-team.
# That file is outside this directory when the private workspace is the git root,
# so a copy of this directory does not include it.
signing_team() {
    if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
        printf '%s' "$DEVELOPMENT_TEAM"
        return 0
    fi
    local toplevel file
    # Prefer <git-toplevel>/.signing-team (private workshop). Fall back to the
    # file next to project.yml (public clone root, or a local override here).
    toplevel="$(git -C "$repo_root" rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$toplevel" ] && [ -f "$toplevel/.signing-team" ]; then
        file="$toplevel/.signing-team"
    elif [ -f "$repo_root/.signing-team" ]; then
        file="$repo_root/.signing-team"
    else
        return 0
    fi
    tr -d '[:space:]' < "$file"
}

cmd_xcconfig() {
    local marketing build team team_line
    marketing="$(git_marketing_version)"
    build="$(git_build_number)"
    team="$(signing_team)"
    if [ -n "$team" ]; then
        case "$team" in
            *[!A-Za-z0-9]*)
                echo "project-generation: error: signing team must be alphanumeric" >&2
                return 1
                ;;
        esac
    fi
    team_line=""
    if [ -n "$team" ]; then
        team_line="DEVELOPMENT_TEAM = $team"
    fi

    if [ -z "$marketing" ]; then
        echo "project-generation: warning: no git tag found — MARKETING_VERSION falls back to $fallback_marketing_version" >&2
        marketing="$fallback_marketing_version"
    fi
    if [ -z "$build" ]; then
        echo "project-generation: warning: no git history found — CURRENT_PROJECT_VERSION falls back to $fallback_build_number" >&2
        build="$fallback_build_number"
    fi

    # Called on every `xcodegen generate` (preGenCommand) AND directly by the git hooks'
    # fresh-project.yml path on every plain `git pull`/`commit`/`checkout`/`rebase` — so skip the
    # rewrite entirely when the values wouldn't change. That keeps those git operations quiet
    # (nothing printed) and keeps the file's mtime untouched when there is genuinely nothing to
    # refresh. Must still CREATE the file when it is missing, regardless of what marketing/build
    # happen to be.
    if [ -f "$xcconfig_path" ] \
        && [ "$(xcconfig_get MARKETING_VERSION)" = "$marketing" ] \
        && [ "$(xcconfig_get CURRENT_PROJECT_VERSION)" = "$build" ] \
        && [ "$(xcconfig_get DEVELOPMENT_TEAM)" = "$team" ]; then
        return 0
    fi

    mkdir -p "$config_dir"
    cat > "$xcconfig_path" <<EOF
// Generated by scripts/project-generation.sh (project.yml options.preGenCommand).
// Regenerated by every \`xcodegen generate\`. Gitignored — do not edit or commit.
//
// These are REAL build settings, read by Xcode while it generates the Info.plist, so a plain
// Xcode Archive is correct with no command-line override and the bundle is never modified after
// signing. A post-build patch of the plist is forbidden.
MARKETING_VERSION = $marketing
CURRENT_PROJECT_VERSION = $build
$team_line
EOF
    echo "project-generation: Config/Version.xcconfig -> $marketing ($build)"
}

cmd_stamp() {
    mkdir -p "$config_dir"
    # Two lines: project.yml's own sha256, then the source-path-set digest (see
    # source_set_digest() above). is_stale() below is the only reader and must stay in lock-step
    # with this exact shape. source_set_digest may fail if project.yml cannot be parsed — if so, do
    # not write a half-formed stamp file that would later be misread.
    local temp_digest
    temp_digest="$(source_set_digest)" || {
        echo "project-generation: error: cannot write stamp — source-set digest failed (see above)" >&2
        return 1
    }
    {
        spec_hash
        printf '%s\n' "$temp_digest"
    } > "$stamp_path"
}

# Emit an Xcode-parseable error block. Every line is prefixed with `error:` so each one shows up in
# the issue navigator, not just in the build log.
guard_error() {
    local line
    for line in "$@"; do
        echo "error: $line"
    done
}

# The ONE definition of "stale" — echo/return only, no printing. Three independent signals, all
# measured against the stamp file (never against the .pbxproj: xcodegen may leave an unchanged
# .pbxproj untouched, while postGenCommand rewrites the stamp on EVERY generate, so a fresh
# generate can never look stale):
#   content — project.yml's sha256 differs from the one it was generated from. This is the
#             git-pull / branch-switch case.
#   mtime   — project.yml is newer than the stamp. Catches an edit whose content happens to
#             round-trip, and simply means "cannot prove this project is current"; the remedy is
#             the same one command.
#   sources — the sha256 of the sorted set of relative file paths under every directory-glob
#             `sources:` root differs from the one recorded at stamp time. Catches a source file
#             added, removed, or renamed under a globbed root WITHOUT project.yml itself changing —
#             xcodegen's directory glob resolves against the filesystem, not against project.yml's
#             text, so the first two signals cannot see this on their own.
# Both the "Verify Generated Project" build-phase guard (cmd_check, below) and the versioned git
# hooks (repo-root `.githooks/`) call this — never a second, disagreeing staleness test.
is_stale() {
    if [ ! -f "$stamp_path" ]; then
        return 0
    fi

    local stamp_content line_count stamp_spec_hash stamp_source_hash
    stamp_content="$(cat "$stamp_path")"
    line_count="$(printf '%s\n' "$stamp_content" | wc -l | tr -d '[:space:]')"
    if [ "$line_count" != "2" ]; then
        return 0
    fi
    stamp_spec_hash="$(printf '%s\n' "$stamp_content" | sed -n '1p')"
    stamp_source_hash="$(printf '%s\n' "$stamp_content" | sed -n '2p')"
    if [[ ! "$stamp_spec_hash" =~ ^[0-9a-f]{64}$ ]] || [[ ! "$stamp_source_hash" =~ ^[0-9a-f]{64}$ ]]; then
        return 0
    fi

    if [ "$stamp_spec_hash" != "$(spec_hash)" ]; then
        return 0
    fi
    if [ -n "$(find "$spec_path" -newer "$stamp_path" 2>/dev/null)" ]; then
        return 0
    fi
    # source_set_digest may now fail if project.yml's sources cannot be parsed. If the digest
    # cannot be computed, we cannot prove the project is current — same verdict as the mtime
    # signal above, so return stale (0).
    local current_source_hash
    current_source_hash="$(source_set_digest)" || return 0
    if [ "$stamp_source_hash" != "$current_source_hash" ]; then
        return 0
    fi
    return 1
}

# Quiet wrapper for callers that only want the yes/no (the git hooks): exit 0 ("stale", i.e.
# regeneration is needed) or 1 ("fresh"), no output either way.
cmd_stale() {
    is_stale
}

cmd_check() {
    local status=0

    local stale=0
    if is_stale; then
        stale=1
    fi

    local team
    team="$(signing_team)"
    if [ -n "$team" ] && grep -q -F "$team" "$spec_path" "$repo_root/Resources/ShotSumo.storekit"; then
        guard_error \
            "The signing team id is present in project.yml or Resources/ShotSumo.storekit." \
            "It belongs in <git-toplevel>/.signing-team only. Generate writes DEVELOPMENT_TEAM into Config/Version.xcconfig."
        status=1
    fi

    if [ "$stale" -eq 1 ]; then
        guard_error \
            "ShotSumo.xcodeproj is STALE — it was not generated from the project.yml currently on disk (typically after a git pull, a branch switch, or an edit to project.yml)." \
            "Xcode has already read this build's settings out of the stale project, so this build CANNOT be trusted and is being stopped rather than silently repaired." \
            "Fix: run 'xcodegen generate' in $repo_root, then close and reopen ShotSumo.xcodeproj in Xcode before building again."
        status=1
    fi

    if [ ! -f "$xcconfig_path" ]; then
        guard_error \
            "Config/Version.xcconfig is missing — MARKETING_VERSION and CURRENT_PROJECT_VERSION would fall back to Xcode defaults." \
            "Fix: run 'xcodegen generate' in $repo_root, then reopen ShotSumo.xcodeproj in Xcode."
        return 1
    fi

    # Version freshness. The xcconfig is written at generation time, so it goes out of date as soon
    # as new commits land (the build number is the commit count) or a new tag is cut. For an
    # ordinary build that is harmless noise; for an ARCHIVE it is the App Store Connect "build
    # number must be strictly higher" rejection, so it is a hard error there. ACTION=install is
    # what xcodebuild/Xcode set for the archive action.
    local archiving=0
    if [ "${ACTION:-}" = "install" ]; then
        archiving=1
    fi

    local expected_build expected_marketing baked_build baked_marketing
    expected_build="$(git_build_number)"
    expected_marketing="$(git_marketing_version)"
    baked_build="$(xcconfig_get CURRENT_PROJECT_VERSION)"
    baked_marketing="$(xcconfig_get MARKETING_VERSION)"

    if [ -n "$expected_build" ] && [ "$baked_build" != "$expected_build" ]; then
        if [ "$archiving" -eq 1 ]; then
            guard_error \
                "This archive would ship CFBundleVersion = $baked_build, but the current commit count is $expected_build — the generated project predates HEAD." \
                "App Store Connect rejects a re-upload whose build number is not strictly higher than the last accepted build for this version." \
                "Fix: run 'xcodegen generate' in $repo_root, reopen ShotSumo.xcodeproj in Xcode, and archive again."
            status=1
        else
            echo "warning: Config/Version.xcconfig has CURRENT_PROJECT_VERSION = $baked_build, current commit count is $expected_build — run 'xcodegen generate' before archiving."
        fi
    fi

    if [ -n "$expected_marketing" ] && [ "$baked_marketing" != "$expected_marketing" ]; then
        if [ "$archiving" -eq 1 ]; then
            guard_error \
                "This archive would ship CFBundleShortVersionString = $baked_marketing, but the newest git tag is $expected_marketing." \
                "Fix: run 'xcodegen generate' in $repo_root, reopen ShotSumo.xcodeproj in Xcode, and archive again."
            status=1
        else
            echo "warning: Config/Version.xcconfig has MARKETING_VERSION = $baked_marketing, newest git tag is $expected_marketing — run 'xcodegen generate' before archiving."
        fi
    fi

    # The paid release must be tagged 2.0.0 or later, and nothing else in the build enforces it.
    # `OriginalPurchase` grandfathers an install whose original version has a major below 2 (issue
    # #126), and on macOS that value is CFBundleShortVersionString — MARKETING_VERSION from
    # Config/Version.xcconfig. Ship a paid build under a 1.x tag
    # and every new customer is grandfathered permanently, silently, and invisibly to any test:
    # grandfathering is honoured only in the production environment, so no sandbox, no local run and
    # no App Review pass can ever reproduce it. The first evidence would be revenue that never
    # arrives, and the version a customer first downloaded cannot be rewritten afterwards.
    #
    # So the severity is chosen by ACTION, which is what separates a build nobody ships from the one
    # artifact that can do the damage. `xcodebuild archive` and Xcode's Product ▸ Archive both set
    # ACTION=install: there the mistake is unrecoverable, so it is an error and the archive fails.
    # Every routine build (Xcode ⌘R, `make local`, `make test`, CI) sets ACTION=build and gets the
    # warning instead — a 1.x tag is the normal, correct state of the tree for the whole of
    # development, and failing those builds would just train everyone to ignore the check.
    #
    # Moved here from the old "Stamp Info.plist from git" build phase (issue #368).
    # `SWIFT_ACTIVE_COMPILATION_CONDITIONS` is exported into every script
    # phase's environment by Xcode, same as `ACTION`. Version read: baked MARKETING_VERSION in
    # Config/Version.xcconfig when present (what ships), else `git describe --tags --abbrev=0`.
    case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *" PAID_SURFACE "*)
            local version="${baked_marketing:-${expected_marketing:-$fallback_marketing_version}}"
            local major="${version%%.*}"
            case "$major" in
                ''|*[!0-9]*) ;;
                *)
                    if [ "$major" -lt 2 ]; then
                        local reason="PAID_SURFACE is on at version ${version} — a major below 2 makes every new customer look like a grandfathered pre-2.0 install, permanently and undetectably. Tag the paid release 2.0.0 or later."
                        if [ "$archiving" -eq 1 ]; then
                            guard_error "$reason"
                            status=1
                        else
                            echo "warning: ${reason} (This is only a warning because ACTION=${ACTION:-unset}; archiving will fail.)"
                        fi
                    fi
                    ;;
            esac
            ;;
    esac

    return "$status"
}

case "${1:-}" in
    xcconfig) cmd_xcconfig ;;
    stamp)    cmd_stamp ;;
    check)    cmd_check ;;
    stale)    cmd_stale ;;
    *)
        echo "usage: scripts/project-generation.sh {xcconfig|stamp|check|stale}" >&2
        exit 2
        ;;
esac
