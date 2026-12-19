# Influx — Design System & Chrome Inventory (`DESIGN.md`)

Authoritative reference for design agents working in **Doop** (or any HTML design canvas).
Read this file, `tokens.css` / `tokens.json`, `images/`, and the relevant
Swift files on `main` (`Influx/Shared/RootView.swift`, `Influx/Shared/Timeline/Broadsheet.swift`,
`RowLayout.swift`) **before** drawing any proposal.

## Freshness gate

Before creating or editing a design canvas for Influx:

```bash
scripts/today-pictures.sh check
```

If it exits non-zero, refresh the committed renders on a Mac (`scripts/today-pictures.sh refresh`)
and commit them before proposing changes.

## Aesthetic direction & tokens

- **Broadsheet look:** Warm paper (`--influx-paper`), ink (`--influx-ink`, `--influx-ink-2`),
  hairline rules (`--influx-rule`), subtle wash (`--influx-wash`), serif reading text
  (`New York` / `ui-serif`), and a 7pt colored source dot (`--influx-source-dot-0..6`).
- **Tokens generated from code:**
  - `tokens.css` — `:root` and `[data-theme="dark"]` CSS custom properties exported directly from
    `Broadsheet.swift` and `RowLayout.swift`. Paste into every Doop HTML frame.
  - `tokens.json` — structured colors, desktop/phone typography scale, and `RowLayout` constants.

## Chrome inventory — what Influx HAS

- **iPad and Mac** share the Desk (`RootView.swift`, `DeskColumns.swift`, ADR 0059).
  The sidebar contains views, source counts, Add Source and sync status.
  It opens on request. On iPad the header and rules span the feed, with
  borderless posts centred at up to 600 points. Opening a page moves the
  posts left and adds a reader on the right. Below 800 points it overlays
  the feed. On Mac the posts fill the available width. Opening the reader
  grows the window by up to 610 points when space permits. Closing the
  reader restores the browsing width.
- **Mac toolbar** shows the sidebar toggle, selected view, count ahead and Find.
  On iPad the timeline header holds the view, count, Find and a button to
  reveal the sidebar when hidden.
- **iPhone chrome:** Top overlay controls and find bar above the timeline.
- **Sheets & overlays:** Sources sheet (with add-source sheets), Views sheet, Thread sheet
  (presented by the timeline view controller), Sync status popover, and "Syncing in Progress" overlay.
- **Product rules:** Oldest-first reading order; nothing is ever inserted above the current viewport;
  timeline rows are Core Graphics bitmaps of fixed final height.

## What Influx DOES NOT HAVE (do not invent these)

- **No idle reader, article queue or folded tab.**
- **No theme picker** (only system Light and Dark Broadsheet themes).
- **No sort toggle** (timeline is strictly oldest-first).
- **No Mac screen capture:** Mac captures are drawn in-process only; if the Mac window toolbar
  is reconstructed from `RootView.swift`'s `.toolbar` items, label it as **redrawn from code**.

## Using these renders in Doop

1. Upload the relevant `docs/design/today/images/*.webp` screenshots onto a **"Today (captured)"**
   frame on your Doop canvas before drawing proposals.
2. Put a **"Sources read"** note on the canvas naming `manifest.json`'s `uiTreeHash` and the Swift
   files read.
3. Paste `docs/design/today/tokens.css` into every proposal HTML frame.
4. Label any redrawn or reconstructed chrome explicitly (for example, Mac toolbar strip).
