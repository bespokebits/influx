# Getting builds onto devices when TestFlight can't take them

In November 2026 the developer account moved from an individual membership to
an organization. While that move runs, Apple turns off most of what the
membership gives: TestFlight takes no new builds, and Xcode Cloud and parts of
App Store Connect stop answering. It can last weeks. Influx and a sibling app
on the same account lost TestFlight at the same time. These are the lessons,
so the next outage costs an hour, not a day.

The move finished on 2026-12-02 and TestFlight takes builds again. It kept
the team ID (`KV99MN4F58`), so nothing in the project's signing changed:
the membership was reassigned to the organization in place, with the same
app IDs and iCloud container. Builds reach the devices through
TestFlight again (AGENTS.md), and sessions don't build locally while it
takes builds. The steps below are only for the next outage, and even then
they come after what a session can do itself (AGENTS.md, "Who does the
work").

When TestFlight takes builds and only Xcode Cloud can't make them, none of
that applies: both apps go to TestFlight from the build machine
(`scripts/ship.sh`, and "When only Xcode Cloud can't build" below).

## Steps: a build on the devices while TestFlight is down

On the build machine, in a session of its own (not over SSH), from an
up-to-date checkout of `main` or the branch to try:

1. Once per machine, set what the script can't guess in
   `~/.config/influx/devices.conf` (local, never committed, no secrets):

   ```sh
   # A wrapper in place of xcodebuild, if the machine needs one; it must keep
   # the build products after it returns.
   INFLUX_LOCAL_XCODEBUILD="<wrapper> --"
   # The test iPhone (xcrun devicectl list devices); else the first paired one.
   INFLUX_IPHONE=<iPhone UDID>
   # The test Mac's provisioning UDID, checked against the Mac profile.
   INFLUX_TEST_MAC=<Mac provisioning UDID>
   # A folder the test Mac can read, for the Mac zip.
   INFLUX_LOCAL_BUILD_OUT=<shared folder>
   ```

2. Build and install on the iPhone. The phone must be paired, unlocked once
   since it started, and in Developer Mode.

   ```sh
   scripts/local-device-build.sh ios
   ```

   It ends `done: Influx Preview <version> (<build>) from <commit> is on the iPhone`.
   If the phone can't be reached (asleep, not unlocked since it started, or
   away), it ends `queued: … installs on its own once the iPhone can be
   reached` instead, and nobody needs to do anything: the build is kept in
   `~/.local/state/influx-local-build/ios/<device>/<bundle ID>/`, and a
   waiter in the background tries every two minutes, with no time limit,
   until it is on the phone. A newer build for the same app replaces one
   still waiting. If the phone answers but won't install the build (it is
   out of space, say), the script or the waiter stops with the phone's
   error and keeps the build; fix it, then start the waiter again (below). The waiter's log is `waiter.log` in that folder. After the
   build machine restarts, start the waiter again with
   `scripts/device-install-queue.sh resume <device> <bundle ID>`.

3. Build for the Mac:

   ```sh
   scripts/local-device-build.sh mac
   ```

   It ends `done: <folder>/Influx-Preview-<commit>.zip`, then says when the
   test Mac's installer last ran.

4. The test Mac installs it on its own within a minute: its installer takes
   the newest zip of each app from that folder, checks the build is signed
   by the team under the app's own bundle ID and is newer than the copy
   installed, quits the app if it runs, replaces it in `/Applications`,
   keeps the replaced copy in
   `~/Library/Application Support/influx-local-install/previous/`, and opens
   it again. Each outcome is a line in `influx-mac-install-status.log` in
   the folder; `influx-mac-heartbeat` beside it is the installer's last run.
   If the app won't open, run
   `system_profiler SPHardwareDataType | grep "Provisioning UDID"` and check
   that the UDID is in the Mac profile.

   **Once per test Mac**, set the installer up from the folder, which the
   build keeps current in `test-mac/`:

   ```sh
   bash <the folder, as the test Mac sees it>/test-mac/setup.sh
   ```

   It builds "Influx Local Installer.app" in `~/Applications` around
   `scripts/test-mac/install-builds.sh`, runs it once in front so macOS can
   ask to let it read the network volume and replace apps (click Allow;
   App Management is in System Settings > Privacy & Security if it was
   missed), and loads a LaunchAgent that runs it every minute. Run it again
   after `scripts/test-mac` changes: the installer runs the copy sealed in
   the app, never the one in the folder.

5. Check the build: the version line on the Sources screen (the About panel
   on the Mac) names the commit, and your
   feeds, saved views and sign-ins are there (Preview shares them with the
   production app).

### The same for Influx itself

Add `--app influx` to steps 2 and 3. The build is the Release configuration
under the production bundle ID, with a build number above Influx's last
TestFlight build (see Build numbers). On the iPhone it replaces the TestFlight
Influx and keeps its data. On the Mac, the installer replaces the copy in
`/Applications` (the TestFlight copy lives there, and two copies of one app
share one store, so it never unpacks one beside it). It installs only a
build numbered above the installed one, so it never replaces a later
TestFlight build.

Each step needs a development profile for `dev.bespokebits.influx` on that
platform that lists the device. The next TestFlight Influx installs over the
local one.

If a step fails, the script prints the failing check and the build log's path.
A profile that has expired, or one that doesn't list the device, can't be fixed
until Apple's services work again (see below).

## What the outage looks like

- The App Store Connect API answers `404 NOT_FOUND` ("The specified resource
  does not exist") for the Xcode Cloud product and its workflows, which it
  read the same morning. Nothing changed on our side. A 404 on ids you didn't
  change means the account, not the code.
- Reads that don't touch Xcode Cloud still work, such as finding the app or
  its testers' group (`testflight.mjs preview-setup`, #287).
- An archive still builds and signs, but the export for upload fails with
  `No Account for Team` and `No signing certificate "iOS Distribution"`.
- Apple can't register a new device or make a new profile meanwhile.

When you see these, stop re-running Xcode Cloud and upload jobs: each run
costs a build number and shows nothing new. Switch to local builds, once
nothing a session can do itself reaches the devices (AGENTS.md, "Who does
the work").

## What still works, and how to keep it working

The development certificate in the build machine's login keychain, and the
development profiles Xcode has already downloaded, keep signing until they
expire. Everything else depends on what was set up before the outage. So, at
any time:

- **Keep a development profile for every bundle ID that must reach a device**:
  each app, and each app extension it embeds. A missing one can't be made
  during an outage, and the target that needs it can't be built.
- **Register every test device before you need it**, the test Mac as well as
  the test iPhone. A Mac app signed with a profile that doesn't list that Mac
  won't open there.
- **Keep the profile's entitlements equal to the app's.** Influx Preview's
  development profiles carry iCloud (Production and Development), the keychain
  groups, App Attest, associated domains and push, so a local build syncs like
  a TestFlight one. `scripts/local-device-build.sh` prints the profile's
  expiry date with every build. Keep one for Influx itself on each platform
  too: in November 2026 the build machine had a Mac one but no iPhone one.
  Without one for the app and platform it builds, the script stops before
  building and says so, instead of failing on the team's wildcard profile.
- **Bluesky signing and field reports.** Since 2026-11-23 the signing service
  (ADR 0033) accepts development-signed builds of Influx and Influx Preview,
  and they send field reports (ADR 0034), so a local build keeps its Bluesky
  sign-in and reports like a TestFlight one.
- **The iPhone needs a profile for each app it runs.** iOS has no way to run
  an app without a profile for its exact bundle ID. While Apple can't make
  one, the iPhone runs only the apps it already has profiles for: on
  2026-11-23 that was Influx Preview, so the latest build reaches the iPhone
  as Preview.

Without a profile, a Mac app can still be signed with the development
certificate alone, but it loses every entitlement Apple restricts: the
application identifier (and with it the data-protection keychain), keychain
groups, iCloud, push and associated domains. Only a team-prefixed app group
remains. An app has to check its own entitlements at run time to survive
that, so treat it as a last resort.

## Which app

Local builds are Influx Preview by default. Preview has its own bundle ID and
shares the reader's iCloud data and sign-ins on purpose (ADR 0042). A local
Preview replaces a TestFlight Preview on the device and keeps its data,
because the bundle ID and team are the same. The next TestFlight Preview
installs over it.

`--app influx` development-signs the production app onto a device. That
replaces the TestFlight Influx there, and the field performance reports
(ADR 0034) from that device then describe the local build. The maintainer
chose this on 2026-11-23: Influx's only testers are internal and the
maintainer is its main reader, so the reports should describe the build
being worked on. Once public testers run Influx, its reports have to describe
what they run, so stop installing local Influx builds then.

Each app keeps its own store and fetches for itself (ADR 0042). Row Details
(ADR 0043) in one app says nothing about the rows the other fetched.

## Build numbers

A local build needs a number that rises with every build and is lower than the
next TestFlight build, so TestFlight installs over it. For Preview the UTC
minute (YYMMDDHHMM) does both, which is why the local and Preview scripts
share it. Influx's TestFlight builds are numbered by Xcode Cloud (1, 2, 3 …),
so a local Influx build is the last TestFlight number and the minute, such as
`19.2611231530`: above 19 and below 20. Set `INFLUX_RELEASE_BUILD_BASE` in
`devices.conf` when Xcode Cloud builds again. If a server refuses builds below
a minimum, check the number against it too.

A build of Influx that the build machine uploads to TestFlight
(`scripts/influx-testflight.sh`) is numbered the same way, with nothing to
set: it reads the highest build number TestFlight has for Influx, on either
platform, and takes that number's first integer and the minute. After Xcode
Cloud's build 55 that is `55.2612180317`, then `55.<a later minute>`; after
Xcode Cloud builds 56 it is `56.<minute>`. So each upload is above the one
before, and Xcode Cloud's next number is above them all. Apple's rules allow
it: a build number is one to three integers separated by periods, at most 18
characters, and a missing integer counts as zero, so 55 is 55.0
(`scripts/build-number.mjs`). The script stops before building when the new
number would not be the highest, which happens only for a second build in
the same minute.

## Signing and handing the build over

- **Build in a session on the build machine, not over SSH.** Signing reads the
  login keychain of the signed-in session. On the same machine, signing over
  SSH once crashed `securityd`, and its disk-space guard refuses archives
  started over SSH.
- **iPhone.** `xcrun devicectl device install app` installs on a paired iPhone
  over the network. The phone needs Developer Mode on.
- **Mac.** Zip the app with `ditto -c -k --keepParent`, which keeps the
  signature intact. On the test Mac, unpack it with `ditto -x -k`, clear the
  quarantine flag (`xattr -dr com.apple.quarantine`), check it with
  `codesign --verify --deep --strict`, then open it. If it won't open, check
  that the Mac's provisioning UDID (`system_profiler SPHardwareDataType`) is in
  the profile.
- **Push.** A development-signed app gets a sandbox push token. CloudKit sorts
  that out itself; any server of our own that sends pushes by token must send
  these to Apple's sandbox gateway.

## When only Xcode Cloud can't build

On 2026-12-17 the developer account reached its Xcode Cloud usage limit
(#494). TestFlight still took builds; only the workflow that builds Influx
could not run. Influx PROD then goes to TestFlight from the build machine, made
by the script that already does this for Influx Preview. To ship it, run
`scripts/ship.sh prod` (AGENTS.md), which runs the second of these from a
worktree of a Preview build's commit:

```sh
scripts/influx-testflight.sh            # archive and export here; nothing is uploaded
scripts/influx-testflight.sh --upload   # archive, upload and wait for both platforms
```

Run it in a session on the build machine, not over SSH, from a clean
checkout. `--upload` is refused unless the commit is on `origin/main`: what
the testers of Influx run is something `main` has had, and a commit that is
not there yet goes out as Influx Preview. `--print` with either form lists the
commands without running them, for a session that may only start a build as
a command of its own.

What it needs:

- Xcode signed in to the team's account. Automatic signing makes what is
  missing in the account and keeps it: a development profile for
  `dev.bespokebits.influx` on each platform for the archives, and an App
  Store profile on each for the exports. The distribution certificates are
  the ones Xcode manages for the team; none is kept in a file.
- The App Store Connect key that `scripts/testflight.mjs` uses (its header
  says where it is kept). The script numbers the build from what TestFlight
  has, so even a run that uploads nothing reads the key.
- In `devices.conf`: the wrapper to run in place of `xcodebuild`, if the
  machine needs one, as `INFLUX_XCODEBUILD`. Without that name the script
  runs the local builds' wrapper, `INFLUX_LOCAL_XCODEBUILD`, rather than a
  bare `xcodebuild`; that one keeps build products an archive does not
  need, so name `INFLUX_XCODEBUILD` where the two would differ.
- Also in `devices.conf`: `INFLUX_SYNC_SERVER`, the address the Xcode Cloud
  workflow keeps in its variable of the same name. The run prints
  `Influx Sync server: set` or `unset`, never the address. A build made
  with it unset has no Influx Cloud section.
- XcodeGen on the PATH.

Every PROD build gets its own version (ADR 0061), such as 0.2.0, worked out from
the last tag and the change notes since. The last command of an upload tags
the commit with it. If only that one fails, both builds are in TestFlight and
the tag is still owed: run the same `app-version.py tag` line again.

What success looks like:

- Without `--upload`, each archive ends `** ARCHIVE SUCCEEDED **`, each
  export ends `** EXPORT SUCCEEDED **`, and the last line is
  `influx-testflight: exported, not uploaded: <folder>/Influx-iOS and
  <folder>/Influx-macOS`. The first folder holds `Influx.ipa` and the second
  `Influx.pkg`, both signed for App Store Connect. Nothing left the machine.
- With `--upload`, each export also says `Upload succeeded`, and the wait
  then prints one line for each platform and exits 0:
  `TestFlight IOS 0.2.0 (55.<minute>): VALID, internal IN_BETA_TESTING` and
  the same for `MAC_OS`. Influx's internal group takes every build by
  itself, so there is no step to add the build to it. It exits 1 when a
  build fails processing, when either platform has not shown up after 30
  minutes, or when the builds have not reached the testers after 90.
  `scripts/testflight.mjs builds` shows the newest builds at any time;
  `status` and `wait` show only Xcode Cloud's runs.

The archives stay in a temp folder that macOS clears after a few days.
Before the upload, `scripts/keep-symbols.sh` keeps each platform's dSYMs in
`~/Library/Application Support/influx-testflight/symbols/<build>/` on the
build machine, about 29 MB a build, and deletes those kept for 30 days. The
upload carries symbols too, so Apple's reports in Xcode are readable without
them. A report that a test install keeps on its device (ADR 0056) is not: it
has addresses only. To read one, unpack the build's dSYMs for its platform
(`tar -xzf`) and, for each frame of a binary of ours, run

```sh
atos -arch arm64 -o dSYMs/<name>.dSYM/Contents/Resources/DWARF/<binary> -offset "$(printf '0x%x' <offsetIntoBinaryTextSegment>)"
```

after checking that `dwarfdump --uuid` on that dSYM prints the frame's
`binaryUUID`. The report's offsets are decimal and `atos` reads every number
as hex: given a decimal one it prints the number back, with no error.

A build made this way can go on to public testers as Xcode Cloud's can
(`scripts/testflight.mjs submit <build> <file>`): its export is made for App
Store Connect, not for internal testing only.

What differs from Xcode Cloud's build:

- **Package pins.** The same: the script copies `Package.resolved` into the
  generated project, as `ci_scripts/ci_post_clone.sh` does, and the archives
  build from those pins alone (`-disableAutomaticPackageResolution`).
- **XcodeGen.** Xcode Cloud downloads the version the hook pins, by its
  digest. Here the build machine's own XcodeGen generates the project.
- **Xcode.** The build machine's, not the version the workflow names.
- **The server's address.** From `devices.conf` or the environment, not from
  the workflow's variable. Keep the two the same.
- **The commit.** The version line names it (`INFLUX_COMMIT`); Xcode Cloud's
  builds leave it empty.
- **Tests.** The script archives; it runs no tests.
- **Ignored files.** Xcode Cloud builds a new clone. Here a gitignored
  `Configs/*.local.xcconfig` left in the checkout is read by the build and
  does not make the working tree count as changed.

When Xcode Cloud builds again, `scripts/testflight.mjs start` needs nothing
changed: its next build number is above every number made here.

## When TestFlight is back

Build Preview through `scripts/ship.sh preview` again, and Influx PROD, when
the maintainer asks for it, through `scripts/ship.sh prod`. Each first upload
installs over the local build on both devices: Xcode Cloud's next Influx
build is numbered 20 or more, above every local `19.<minute>` build. Once it has
reached the devices, set `INFLUX_RELEASE_BUILD_BASE` in `devices.conf` to
the newest Influx TestFlight build before the next local Influx build, or
the Mac installer skips it as older. Keep `local-device-build.sh` for the
next outage. While TestFlight takes builds, a change reaches the devices
through TestFlight, never through a local build.

After 2026-12-02 this needed no change in the project, because the team ID
stayed. If a later move ever changes the team ID, change
`Configs/DevelopmentTeam.xcconfig`, `APPLE_TEAM_ID` in
`server/oauth-worker/wrangler.toml` and the deploy's App Attest key, and
regenerate the site-association file from its template
(`server/oauth-worker/README.md`), a day before the first build under the
new team is installed.
