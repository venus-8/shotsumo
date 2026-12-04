# ShotSumo design system

> **Status:** Design source-of-truth for ShotSumo's visual identity — tokens + visual target.
> **Last verified:** 2026-07-24
> **Maintenance:** update this doc, `tokens.json`, and `../design-public/mockups.html` in the
> same PR/commit as any design/token change; do not let them drift out of sync.

## What this is

This folder is the design source of truth for ShotSumo — a native macOS (Swift 6, SwiftUI +
AppKit) menu-bar screenshot + annotation app, macOS 27.0+, light and dark. The visual identity
is the **sumo-ring**: Shu (朱) vermilion + Ai (藍) indigo accents on warm-clay / ink-black
neutrals, set in the platform's own faces (SF Pro, SF Mono, New York).

## Files

- **`tokens.json`** — canonical token values, W3C DTCG format. Every colour, type, spacing,
  radius, size, and stroke value used anywhere in the app or its design collateral lives here.
- **`../design-public/mockups.html`** — the visual target: a self-contained HTML deck of the 4
  redesigned screens (menu bar, capture overlay, annotation editor, preferences), light and dark.

## Consumers & the sync rule

`tokens.json` is hand-synced to three consumers:

1. `../design-public/mockups.html` — CSS custom properties.
2. `../Sources/Design/Theme.swift` — Swift mirror (`Theme.*`); raw hex/px live only there.
3. `Sources/Editor/Annotation.swift` `AnnotationStyle` — per-annotation colour/stroke (defaults from `Theme`).

**Same-PR rule:** change a token value and update every consumer that uses it in the SAME commit
or they drift. There is no codegen pipeline yet — this is deliberate; the token set is small
enough that a hand-sync with an explicit rule is cheaper than build tooling right now.

## Token naming

Every token in `tokens.json` carries a `$extensions.shotsumo.aliases` block with the canonical
CSS custom-property name and the future Swift name, e.g.:

| Token | CSS alias | Swift alias |
|---|---|---|
| `color.accent` | `--color-accent` | `Theme.Color.accent` |
| `spacing.m` | `--space-m` | `Theme.Space.m` |

Consume tokens by **name**, never by raw hex/px value. If a new value is needed, extend the
scale in `tokens.json` (e.g. add a new spacing or radius step) rather than introducing an
off-grid one-off value at a call site.

## Theming

Light values live in each token's `$value`; dark values (where they exist) live in
`$extensions["shotsumo.dark"]`. These resolve via CSS custom properties in the mockups (four
theme blocks: `:root`, `prefers-color-scheme: dark`, and the two explicit
`:root[data-theme="…"]` overrides) and, eventually, via a `Theme` layer in Swift.

**Annotation colours are the one exception:** `color.annotation.*` are absolute sRGB values,
baked directly into the exported PNG at flatten time. They have **no** dark variant — omit
`shotsumo.dark` for these tokens, always.

## Window chrome

Titlebar, traffic lights, and menu-bar vibrancy use macOS **system materials**
(`NSVisualEffectView`, semantic `NSColor`s) in the real app — they are not brand tokens and are
not themeable by us. `mockups.html` approximates them with local `--win-*` / `--menu-*` CSS
variables purely so the deck renders standalone in a browser; those variables are intentionally
absent from `tokens.json`.

## Advisory, not a blocker

This system should guide, not gate. Follow it where it speaks. Where it's silent — a control or
state the tokens don't yet cover — use judgment consistent with the identity described above,
ship it, and backfill the missing token (plus its consumers) in a follow-up.

## Divergence note

The current shipping app hardcodes the annotation ink to red `(1.0, 0.176, 0.176)` at a fixed
6px stroke, with no colour or stroke-width UI. The redesign introduces the colour-well and
stroke-width switch captured in `mockups.html`, and shifts the brand accent from a legacy
orange/amber used in early icon-generation drafts to Shu vermilion (`color.accent`,
`#D63B22` / `#F1543A`). Any older drafts still showing that legacy accent should be
reconciled with this token set in a future PR.
