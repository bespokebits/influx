# Influx

<img src="Influx/iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png" alt="Influx app icon: three coloured sheets of paper dropping into a slot" width="128" align="right">

**A news & social media reader designed for completionists.**
Influx shows Bluesky, Mastodon and RSS together in one timeline. It runs on
iPhone, iPad and Mac.

- **Keeps your place.** Influx reads top to bottom, oldest first, and
  remembers exactly where you stopped, on every device, through iCloud. A post
  that arrives late, say from a feed that was down, lands where you are now
  rather than above you, so nothing slips past.
- **Built for performance.** Scrolling stays smooth across thousands of posts
  at 120 Hz. Every row is laid out and drawn before it reaches the screen.

Influx is in early development.

## What it does

- **Three services, one timeline.** RSS (with OPML import), Bluesky and
  Mastodon, with as many accounts on each as you like. A post that reaches you
  twice, such as a boost from two people you follow or a Bluesky post bridged
  to the fediverse, shows once.
- **Catching up.** New posts arrive below you, and the timeline only follows
  the live edge when you're already there. An unread pill shows how much is
  left.
- **Synced through iCloud.** Subscriptions, saved views and filters sync along
  with your place. Sign in to Bluesky and Mastodon on each device.
  Influx Premium can also sync your encrypted recent post positions and
  reading history. Your social posts stay on your devices.
- **Saved views and filters.** Build views over any mix of sources, and hide
  posts by keyword or regular expression, everywhere or in one view.
  In **Views & Filters → Transfer Views & Filters**, load the current settings
  and copy the document. Paste it on the other device, review the changes
  and choose **Import**. The import adds copies and skips missing sources.
  It never subscribes to a feed. The document contains view names, filter
  patterns and hashes of source identifiers. Treat it as private.
- **Shortcuts.** Choose **Get Unread Count** and a saved view. After local
  authentication, the action counts cached rows after that view’s last-read
  marker, with filters and duplicate merging applied. A new view without a
  marker returns zero. The on-screen pill counts rows below the window, so
  scrolling back can change the pill without changing the Shortcut result.
  The action never refreshes feeds. If you delete the view, choose another.
- **Bookmarks.** Like, boost and bookmark posts, open the whole thread, and
  find everything you've saved in one Bookmarks view.
- **Media that behaves.** Link cards, quote posts and images are sized before
  they appear, and videos never autoplay.

## How it's built

| Part | What it holds |
| --- | --- |
| `InfluxKit/` | Everything that isn't UI: connectors, the store, sync merge rules, timeline logic. It builds and tests on Linux too. |
| `Influx/Shared`, `Influx/iOS`, `Influx/macOS` | The apps: a SwiftUI shell around the platform collection views. |
| `server/oauth-worker/` | The small Cloudflare Worker behind Bluesky sign-in. |

Swift 6 with strict concurrency, Swift Testing, and one third-party package
([GRDB](https://github.com/groue/GRDB.swift)).

## Building

You need a Mac with Xcode 27 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
xcodegen generate && open Influx.xcodeproj   # then the Influx-iOS or Influx-macOS scheme
scripts/verify.sh                            # the full check, including both apps' tests
(cd InfluxKit && swift test)                 # the package on its own
```

## Contributing

Issues, ideas and pull requests are welcome. Please read
[CONTRIBUTING.md](CONTRIBUTING.md) first: it says how they are handled here,
and asks for an issue before anything larger than a small fix. Security
problems go through [SECURITY.md](SECURITY.md), not public issues.

## License

Influx is licensed under the [GNU General Public License v3.0](LICENSE).
Contributions are welcome under the terms in [CONTRIBUTING.md](CONTRIBUTING.md).

If this is useful to you, you can [buy us a coffee](https://buymeacoffee.com/bespokebits).
