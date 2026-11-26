#!/bin/bash
# Run once on the test Mac, from the build machine's shared folder, where
# scripts/local-device-build.sh mac keeps a copy of this folder:
#   bash <shared folder>/test-mac/setup.sh
# Running it again updates or repairs the installer. It builds
# "Influx Local Installer.app" in ~/Applications around install-builds.sh,
# runs it once in front so macOS can ask to let it read the shared folder and
# replace the apps (click Allow), then loads a LaunchAgent that runs it every
# minute. From then on each local Mac build installs on its own.
#
# --no-load builds the app and the LaunchAgent's file and stops there,
# without running or loading either (to try it out).
#
# Why an app: macOS asks an app, not a bare bash, for access to a network
# volume and for leave to change other apps, and remembers the answer for
# that app alone. A grant to bash would cover every script launchd starts.
set -euo pipefail

load=1
[[ "${1:-}" != --no-load ]] || load=0
here="$(cd "$(dirname "$0")" && pwd)"
share="$(dirname "$here")"
team="$(tr -cd 'A-Za-z0-9' <"$here/team")"
[[ -n "$team" ]] || { echo "setup: no team ID in $here/team" >&2; exit 1; }
[[ "$share" != *[\"\\]* ]] || { echo "setup: the folder's path has a quote or backslash: $share" >&2; exit 1; }

label=dev.bespokebits.influx.local-install
applet="$HOME/Applications/Influx Local Installer.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
state="$HOME/Library/Application Support/influx-local-install"
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$state"

# The applet runs the copy of install-builds.sh sealed inside it, never the
# one in the shared folder, so what runs here changes only when this is run.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat >"$work/main.applescript" <<EOF
try
  do shell script "INFLUX_MAC_SHARE=" & quoted form of "$share" & " INFLUX_MAC_TEAM=$team /bin/bash " & quoted form of (POSIX path of (path to resource "install-builds.sh"))
end try
EOF
osacompile -o "$work/Influx Local Installer.app" "$work/main.applescript"
cp "$here/install-builds.sh" "$work/Influx Local Installer.app/Contents/Resources/install-builds.sh"
# No Dock icon each minute.
plutil -replace LSUIElement -bool true "$work/Influx Local Installer.app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$label" "$work/Influx Local Installer.app/Contents/Info.plist"
codesign --force --sign - "$work/Influx Local Installer.app"

cat >"$work/$label.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>$applet/Contents/MacOS/applet</string></array>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
plutil -lint -s "$work/$label.plist"

if [[ "$load" == 0 ]]; then
  rm -rf "$applet"; mv "$work/Influx Local Installer.app" "$applet"; mv "$work/$label.plist" "$plist"
  echo "built $applet and $plist; not loaded"
  exit 0
fi
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -rf "$applet"
mv "$work/Influx Local Installer.app" "$applet"
mv "$work/$label.plist" "$plist"

echo "Installing the newest build now. If macOS asks whether Influx Local Installer may access files on a network volume, or update or delete other apps, click Allow."
open -W "$applet"
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "loaded: $(launchctl print "gui/$(id -u)/$label" | grep -m1 'state =' | xargs)"
echo "last result: $(tail -n 1 "$share/influx-mac-install-status.log" 2>/dev/null || echo 'none yet')"
