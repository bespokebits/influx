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

- **Broadsheet look, Line palette (ADR 0060):** Neutral paper (`--influx-paper`), ink
  (`--influx-ink`, `--influx-ink-2`), hairline rules (`--influx-rule`), subtle wash
  (`--influx-wash`), a selected sidebar row (`--influx-selected`), serif reading text
  (`New York` / `ui-serif`), and a 7pt colored source dot (`--influx-source-dot-0..6`).
  Chrome is flat: no glass, no bordered buttons. Avatars, link cards and media keep full colour.
- **Tokens generated from code:**
  - `tokens.css` — `:root` and `[data-theme="dark"]` CSS custom properties exported directly from
    `Broadsheet.swift` and `RowLayout.swift`. Paste into every Doop HTML frame.
  - `tokens.json` — structured colors, desktop/phone typography scale, and `RowLayout` constants.

## Chrome inventory — what Influx HAS

- **iPad and Mac** share the Desk (`RootView.swift`, `DeskColumns.swift`, ADR 0059).
  The sidebar contains views (All, Bookmarks, saved views) with counts, then
  sources by service with counts; a service with several sources expands to
  list them. Choosing a service or a source shows only that on the timeline
  (ADR 0060). Its foot holds one Add menu (New View, Add Account, Add RSS
  Feed), Settings and the sync line. A view's row menu edits it.
  It opens on request. On iPad the header and rules span the feed, with
  borderless posts centred at up to 600 points. Opening a page moves the
  posts left and adds a reader on the right. Below 800 points it overlays
  the feed. On Mac the posts fill the available width. Opening the reader
  grows the window by up to 610 points when space permits. Closing the
  reader restores the browsing width. The edge between the posts and the
  reader drags on both, and the reader opens at the width it was left at.
- **Mac toolbar** shows the sidebar toggle, selected view, count ahead and Find.
  On iPad the timeline header holds the view, count, Find and a button to
  reveal the sidebar when hidden.
- **iPhone chrome:** A strip above the timeline: the view menu (views, sources, Add, Edit),
  sync, Find and Settings; the find bar replaces it while finding.
- **Sheets & overlays:** Settings (accounts, feeds, Influx Cloud with its iCloud comparison,
  Transfer Views & Filters), Add sheets (view, account, feed), a view's editor (name, sources,
  filters; All has filters only), Thread sheet
  (presented by the timeline view controller), Sync status popover, and "Syncing in Progress" overlay.
- **Product rules:** Oldest-first reading order; nothing is ever inserted above the current viewport;
  timeline rows are Core Graphics bitmaps of fixed final height.

## What Influx DOES NOT HAVE (do not invent these)

- **No idle reader, article queue or folded tab.**
- **No theme picker** (only system Light and Dark Broadsheet themes).
- **No separate filters list** and no "Edit Views & Filters" screen: a view owns its filters.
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
