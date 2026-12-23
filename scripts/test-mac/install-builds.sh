#!/bin/bash
# Runs on the test Mac every minute, inside "Influx Local Installer.app"
# (setup.sh makes it): installs the newest local build of Influx and of
# Influx Preview that scripts/local-device-build.sh left in the build
# machine's shared folder, so a local build reaches the test Mac with nobody
# at it (private/device-builds.md).
#
# For each app it takes the newest zip by time, and installs it once:
#   - only if it is signed by the team with an Apple-issued certificate under
#     the app's own bundle ID;
#   - only if its build number is above the installed one, so a local build
#     never replaces a later TestFlight build;
#   - quitting the app first if it runs (and opening it again after), and
#     keeping the copy it replaced in the installer's folder.
# Each outcome is one line in influx-mac-install-status.log in the shared
# folder, and each run writes the time to influx-mac-heartbeat beside it.
#
# It runs under macOS's bash 3.2, so no newer bash features. It always exits
# 0: the applet would show any error as a dialog, and the log has it.
#
# Environment (the applet sets the first two):
#   INFLUX_MAC_SHARE   the shared folder, as this Mac sees it
#   INFLUX_MAC_TEAM    the team ID builds must be signed by
#   INFLUX_MAC_APPS    where the apps live (default /Applications)
#   INFLUX_MAC_STATE   the installer's own folder
#                      (default ~/Library/Application Support/influx-local-install)
#   INFLUX_MAC_PLISTBUDDY  PlistBuddy (for tests)
set -u

share="${INFLUX_MAC_SHARE:-}"
team="${INFLUX_MAC_TEAM:-}"
apps="${INFLUX_MAC_APPS:-/Applications}"
state="${INFLUX_MAC_STATE:-$HOME/Library/Application Support/influx-local-install}"
plistbuddy="${INFLUX_MAC_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
machine="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
log="$share/influx-mac-install-status.log"

[[ -n "$share" && -n "$team" ]] || { echo "install-builds: INFLUX_MAC_SHARE and INFLUX_MAC_TEAM are needed" >&2; exit 0; }
mkdir -p "$state"

# The share isn't mounted, or macOS hasn't let this installer read it yet:
# say so once in the installer's own log, not every minute.
if ! ls "$share" >/dev/null 2>&1; then
  if [[ ! -e "$state/noted-no-share" ]]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) can't read $share (not mounted, or not allowed: run setup.sh again and click Allow)" >>"$state/installer.log"
    touch "$state/noted-no-share"
  fi
  exit 0
fi
rm -f "$state/noted-no-share"
date -u +%Y-%m-%dT%H:%M:%SZ >"$share/influx-mac-heartbeat" 2>/dev/null || true

say() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $machine $*" >>"$log"; }
info() { "$plistbuddy" -c "Print :$1" "$2/Contents/Info.plist" 2>/dev/null; }

# Whether dotted build number $1 is above $2 (19.2611261810 > 19.2611230141).
above() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, "."); k = n > m ? n : m
    for (i = 1; i <= k; i++) {
      p = i <= n ? x[i] + 0 : 0; q = i <= m ? y[i] + 0 : 0
      if (p > q) exit 0
      if (p < q) exit 1
    }
    exit 1
  }'
}

is_running() { pgrep -x "$1" >/dev/null 2>&1; }

# install <app name> <bundle ID> <zip prefix>
install() {
  local name="$1" bundle="$2" prefix="$3"
  local zip z key seen unpack app installed version was_running=""
  # The newest zip for this app. Influx-*.zip also matches Influx Preview's
  # zips, so those are left out by name.
  zip=""
  # shellcheck disable=SC2012 # build zips are named <app>-<commit>.zip, no odd characters
  while read -r z; do
    if [[ "$prefix" == Influx && "$(basename "$z")" == Influx-Preview-* ]]; then continue; fi
    zip="$z"; break
  done < <(ls -t "$share/$prefix"-*.zip 2>/dev/null)
  [[ -n "$zip" ]] || return 0
  key="$(basename "$zip")"
  # Each zip is acted on once, whatever the outcome. A rebuild at the same
  # commit replaces the zip under the same name, so a zip is known by its
  # name, time and size, not its name alone.
  seen="$key $(date -r "$zip" +%s) $(wc -c <"$zip" | tr -d ' ')"
  [[ "$(cat "$state/$bundle.done" 2>/dev/null)" != "$seen" ]] || return 0

  rm -rf "$state/unpack."*
  unpack="$(mktemp -d "$state/unpack.XXXXXX")"
  if ! ditto -x -k "$zip" "$unpack" 2>/dev/null || [[ ! -d "$unpack/$name.app" ]]; then
    say "refused $key: no $name.app in it"
    echo "$seen" >"$state/$bundle.done"; rm -rf "$unpack"; return 0
  fi
  app="$unpack/$name.app"
  xattr -dr com.apple.quarantine "$app" 2>/dev/null || true

  # A matching team alone could come from a self-signed certificate, so the
  # requirement also pins an Apple-issued certificate and the bundle ID.
  if ! codesign --verify --deep --strict \
      -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\" and identifier \"$bundle\"" \
      "$app" 2>/dev/null; then
    say "refused $key: not signed by team $team as $bundle"
    echo "$seen" >"$state/$bundle.done"; rm -rf "$unpack"; return 0
  fi

  version="$(info CFBundleVersion "$app")"
  installed="$(info CFBundleVersion "$apps/$name.app" || true)"
  if [[ -n "$installed" ]] && ! above "$version" "$installed"; then
    say "skipped $key: build $version is not above the installed $installed"
    echo "$seen" >"$state/$bundle.done"; rm -rf "$unpack"; return 0
  fi

  if is_running "$name"; then
    was_running=1
    osascript -e "tell application id \"$bundle\" to quit" >/dev/null 2>&1 || pkill -TERM -x "$name" 2>/dev/null || true
    for _ in $(seq 40); do is_running "$name" || break; sleep 0.5; done
    if is_running "$name"; then
      # Not marked done: the next run tries again.
      say "waiting on $key: $name didn't quit"
      rm -rf "$unpack"; return 0
    fi
  fi

  rm -rf "$state/previous/$name.app"
  mkdir -p "$state/previous"
  if [[ -d "$apps/$name.app" ]] && ! mv "$apps/$name.app" "$state/previous/$name.app" 2>/dev/null; then
    # macOS asks before an app changes another app (App Management), and
    # can't ask from the background. Not marked done: the next run tries again.
    if [[ "$(cat "$state/noted-app-management" 2>/dev/null)" != "$seen" ]]; then
      say "waiting on $key: not allowed to replace $apps/$name.app; turn on Influx Local Installer in System Settings > Privacy & Security > App Management"
      echo "$seen" >"$state/noted-app-management"
    fi
    rm -rf "$unpack"; return 0
  fi
  if ! mv "$app" "$apps/$name.app"; then
    [[ -d "$state/previous/$name.app" ]] && mv "$state/previous/$name.app" "$apps/$name.app"
    say "failed $key: couldn't move the new $name.app into $apps; kept the old one"
    rm -rf "$unpack"; return 0
  fi
  rm -rf "$unpack" "$state/noted-app-management"
  echo "$seen" >"$state/$bundle.done"
  if [[ -n "$was_running" ]]; then
    open "$apps/$name.app" 2>/dev/null || true
    say "installed $key build $version; app running"
  else
    say "installed $key build $version"
  fi
}

install "Influx" dev.bespokebits.influx Influx
install "Influx Preview" dev.bespokebits.influx.preview Influx-Preview
exit 0
