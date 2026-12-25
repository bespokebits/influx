#!/usr/bin/env bash
# Builds Influx Preview (ADR 0042), or Influx itself, on this Mac from the
# checked-out commit, signed for development, and puts it on the test devices
# without TestFlight. It is for when TestFlight can't take builds
# (private/device-builds.md); when it can, scripts/preview-testflight.sh is the
# way builds reach devices.
#
#   scripts/local-device-build.sh ios [--app influx] [--device <udid>] [--no-install]
#       Build for a paired iPhone and install it over the network. It
#       replaces the same app from TestFlight (same bundle ID and team, so
#       its data and sign-ins stay). If the phone can't be reached, the build
#       is kept and installs on its own once it can
#       (scripts/device-install-queue.sh).
#   scripts/local-device-build.sh mac [--app influx]
#       Build for macOS and zip the app for the test Mac, whose installer
#       (scripts/test-mac, set up once) installs it within a minute.
#
#   --app preview|influx  which app (default preview). Influx is the
#                      production app, Release configuration: only while its
#                      testers are internal (AGENTS.md, private/device-builds.md).
#   --update-profiles  let Xcode create or renew profiles (needs a working
#                      account in Xcode → Settings → Accounts). Without it the
#                      build uses only the profiles Xcode already has, and
#                      stops before building if none is for this app.
#   --no-install       build and check only; leave the iPhone alone
#
# The development profiles carry every entitlement the app uses (iCloud on
# Production, the keychain groups, App Attest, push), so a local build syncs
# like a TestFlight one. A device must be listed in its platform's profile;
# the script checks.
#
# ~/.config/influx/devices.conf (local, never committed, no secrets) may set:
#   INFLUX_LOCAL_XCODEBUILD  the command to run in place of `xcodebuild` for
#                            this script (else INFLUX_XCODEBUILD). A wrapper
#                            must keep the build products after it returns.
#   INFLUX_IPHONE            the iPhone's UDID (else the first paired iPhone)
#   INFLUX_TEST_MAC          the test Mac's provisioning UDID, checked against
#                            the Mac profile
#   INFLUX_LOCAL_BUILD_OUT   where the Mac zip goes (default: a folder in TMPDIR)
#   INFLUX_RELEASE_BUILD_BASE  Influx's last TestFlight build number (default 19)
#
# Preview's build number is the UTC minute (YYMMDDHHMM), as
# scripts/preview-testflight.sh numbers its builds, so the next TestFlight
# build installs over this one. Influx's TestFlight builds are numbered by
# Xcode Cloud (1, 2, 3 …), so its local build is the last one and the minute,
# such as 19.2611231530: above 19, below 20, so the next TestFlight build
# still installs over it.
#
# Run it in a session on the build machine, not over SSH: signing reads the
# login keychain of the signed-in session.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

platform="${1:-}"; [[ "$platform" == ios || "$platform" == mac ]] || usage
shift
device="" install=1 update_profiles=0 app=preview
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) app="${2:?--app needs preview or influx}"; shift 2
      [[ "$app" == preview || "$app" == influx ]] || usage ;;
    --device) device="${2:?--device needs a udid}"; shift 2 ;;
    --no-install) install=0; shift ;;
    --update-profiles) update_profiles=1; shift ;;
    *) usage ;;
  esac
done

if [[ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ]]; then
  echo "local-device-build: run this in a session on the build machine, not over SSH" >&2
  exit 1
fi

# devices.conf; ~/.config/flux is its older home.
devices_env="${INFLUX_DEVICES_ENV:-}"
if [[ -z "$devices_env" ]]; then
  devices_env="$HOME/.config/influx/devices.conf"
  [[ -f "$devices_env" ]] || devices_env="$HOME/.config/flux/devices.conf"
fi
env_xcodebuild="${INFLUX_LOCAL_XCODEBUILD:-${INFLUX_XCODEBUILD:-}}"
# shellcheck source=/dev/null
[[ -f "$devices_env" ]] && source "$devices_env"
read -r -a xcodebuild_cmd <<<"${env_xcodebuild:-${INFLUX_LOCAL_XCODEBUILD:-${INFLUX_XCODEBUILD:-xcodebuild}}}"

container=iCloud.dev.bespokebits.influx
if [[ "$app" == influx ]]; then
  bundle_id=dev.bespokebits.influx config=Release name="Influx" scheme_prefix=Influx
else
  bundle_id=dev.bespokebits.influx.preview config=Preview name="Influx Preview" scheme_prefix=InfluxPreview
fi
team="$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Configs/DevelopmentTeam.xcconfig | head -n1)"
[[ -n "$team" ]] || { echo "local-device-build: no DEVELOPMENT_TEAM in Configs/DevelopmentTeam.xcconfig" >&2; exit 1; }
commit="$(git rev-parse --short=7 HEAD)"
minute="$(date -u +%y%m%d%H%M)"
if [[ "$app" == influx ]]; then build="${INFLUX_RELEASE_BUILD_BASE:-19}.$minute"; else build="$minute"; fi
if [[ -n "$(git status --porcelain)" ]]; then
  echo "note: the working tree has changes; the build includes them, and its version line names $commit" >&2
fi

xcodegen generate --quiet --spec project.yml

if [[ "$platform" == ios ]]; then
  device="${device:-${INFLUX_IPHONE:-}}"
  if [[ -z "$device" ]]; then
    devices="$(mktemp -t influx-devices)"
    xcrun devicectl list devices --json-output "$devices" >/dev/null 2>&1 || true
    device="$(python3 -I -c '
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hp, cp = d.get("hardwareProperties", {}), d.get("connectionProperties", {})
    if hp.get("deviceType") == "iPhone" and hp.get("reality") == "physical" and cp.get("pairingState") == "paired":
        print(hp["udid"]); break
' "$devices" 2>/dev/null || true)"
    rm -f "$devices"
  fi
  [[ -n "$device" ]] || { echo "local-device-build: no paired iPhone; pass --device <udid> (xcrun devicectl list devices)" >&2; exit 1; }
  scheme="$scheme_prefix-iOS" destination="id=$device" products="$config-iphoneos"
else
  scheme="$scheme_prefix-macOS" destination="platform=macOS" products="$config"
fi

# The development profile Xcode already has for this app on this platform,
# when the build may not make one: without it Xcode falls back to the team's
# wildcard profile and fails on every restricted entitlement.
has_profile() {  # <team.bundle id> <iOS|OSX>
  local f
  for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/* \
           "$HOME/Library/MobileDevice/Provisioning Profiles"/*; do
    [[ -f "$f" ]] || continue
    openssl smime -inform der -verify -noverify -in "$f" 2>/dev/null | python3 -I -c '
import datetime, plistlib, sys
p = plistlib.loads(sys.stdin.buffer.read())
e = p.get("Entitlements", {})
ident = e.get("application-identifier") or e.get("com.apple.application-identifier")
alive = p["ExpirationDate"] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
sys.exit(0 if ident == sys.argv[1] and sys.argv[2] in p.get("Platform", []) and p.get("ProvisionedDevices") and alive else 1)
' "$1" "$2" && return 0
  done
  return 1
}
if [[ "$update_profiles" == 0 ]]; then
  profile_platform=iOS; [[ "$platform" == mac ]] && profile_platform=OSX
  if ! has_profile "$team.$bundle_id" "$profile_platform"; then
    echo "local-device-build: Xcode has no development profile for $bundle_id on $platform, so $name can't be signed for it" >&2
    [[ "$app" == influx ]] && echo "  build Influx Preview instead (leave out --app influx), or" >&2
    echo "  pass --update-profiles to let Xcode make one (needs Apple's services working; private/device-builds.md)" >&2
    exit 1
  fi
fi

fail() { echo "local-device-build: $*" >&2; exit 1; }

# Whether the app is signed to sync as a TestFlight build does, reading each
# entitlement by its own key; prints the first that is wrong.
check_grants() {  # <app> <iCloud container> <keychain group>
  codesign -d --entitlements - --xml "$1" 2>/dev/null | python3 -I -c '
import plistlib, sys
container, group = sys.argv[1:]
granted = plistlib.loads(sys.stdin.buffer.read())
for key, want, right in (
    ("com.apple.developer.icloud-container-identifiers", container, lambda v: isinstance(v, list) and container in v),
    ("com.apple.developer.icloud-container-environment", "Production", lambda v: v == "Production"),
    ("keychain-access-groups", group, lambda v: isinstance(v, list) and group in v),
):
    if not right(granted.get(key)):
        sys.exit(print(f"{want} under {key}") or 1)
' "$2" "$3" 2>/dev/null
}

extra=()
[[ "$update_profiles" == 1 ]] && extra+=(-allowProvisioningUpdates)
# The version the next TestFlight build would get (ADR 0061). It tags nothing.
if [[ -f scripts/app-version.py ]]; then
  version="$(python3 scripts/app-version.py next)" || fail "no version for $name, so nothing was built"
  extra+=("MARKETING_VERSION=$version")
fi
log="$(mktemp -t influx-local-build)"
echo "building $scheme ($build) at $commit; log: $log"
if ! "${xcodebuild_cmd[@]}" -project "$PWD/Influx.xcodeproj" -scheme "$scheme" -configuration "$config" \
    -destination "$destination" ${extra[@]+"${extra[@]}"} \
    "CURRENT_PROJECT_VERSION=$build" "INFLUX_COMMIT=$commit" build >"$log" 2>&1; then
  grep -E "error:" "$log" | sort -u | head -20 >&2 || true
  echo "local-device-build: the build failed; full log: $log" >&2
  exit 1
fi

# The app's path: the products folder the build's log names, and the app's
# name, which may have a space in it.
products_dir="$(grep -oE "/[^ ]*/Build/Products/$products/" "$log" | tail -n1 || true)"
app_path="$products_dir$name.app"
[[ -d "$app_path" ]] || { echo "local-device-build: the built app is not named in the log: $log" >&2; exit 1; }

# Check what was built before it goes anywhere.
codesign --verify --deep --strict "$app_path"
if [[ "$platform" == ios ]]; then info="$app_path/Info.plist" profile="$app_path/embedded.mobileprovision"
else info="$app_path/Contents/Info.plist" profile="$app_path/Contents/embedded.provisionprofile"; fi
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2"; }
[[ "$(plist CFBundleIdentifier "$info")" == "$bundle_id" ]] || fail "the bundle ID is not $bundle_id"
[[ "$(plist CFBundleVersion "$info")" == "$build" ]] || fail "the build number is not $build"
[[ "$(plist InfluxCloudKitContainer "$info")" == "$container" ]] || fail "the app does not sync with $container"
missing="$(check_grants "$app_path" "$container" "$team.dev.bespokebits.influx")" || fail "the signature does not grant ${missing:-anything readable}"
[[ -f "$profile" ]] || fail "no provisioning profile is embedded"
listed="$(openssl smime -inform der -verify -noverify -in "$profile" 2>/dev/null | python3 -I -c '
import plistlib, sys
p = plistlib.loads(sys.stdin.buffer.read())
print(p["ExpirationDate"].date())
print("\n".join(p.get("ProvisionedDevices", [])))
')"
echo "profile: development, expires $(head -n1 <<<"$listed")"
target="$device"; [[ "$platform" == mac ]] && target="${INFLUX_TEST_MAC:-}"
if [[ -n "$target" ]]; then
  [[ $'\n'"$listed"$'\n' == *$'\n'"$target"$'\n'* ]] || fail "the profile does not list $target, so it won't open there"
fi

if [[ "$platform" == ios ]]; then
  if [[ "$install" == 0 ]]; then echo "built and checked, not installed: $app_path"; exit 0; fi
  # The queue keeps a copy until it is on the phone, since the build folder
  # gets cleaned up, and replaces any older build still waiting for it.
  queue=scripts/device-install-queue.sh
  label="$name $(plist CFBundleShortVersionString "$info") ($build) from $commit"
  "$queue" stage "$device" "$bundle_id" "$app_path" "$label" >/dev/null
  echo "installing on $device"
  status=0
  "$queue" wait "$device" "$bundle_id" --attempts 1 || status=$?
  if [[ "$status" == 75 ]]; then
    # Not reachable now (asleep, locked since it started, or away): a waiter
    # in the background tries every few minutes until it is.
    "$queue" resume "$device" "$bundle_id"
    echo "queued: $label installs on its own once the iPhone can be reached"
  elif [[ "$status" != 0 ]]; then
    exit "$status"
  fi
else
  tmp="${TMPDIR:-/tmp}"
  out="${INFLUX_LOCAL_BUILD_OUT:-${tmp%/}/influx-local-build}"
  mkdir -p "$out"
  zip="$out/${name// /-}-$commit.zip"
  # Written under another name and renamed when whole, so whatever watches
  # the folder never opens a zip that is still being written.
  partial="$out/.${name// /-}-$commit.zip.partial"
  rm -f "$partial"
  ditto -c -k --keepParent "$app_path" "$partial"
  mv -f "$partial" "$zip"
  # Only the newest zip of each app is installed, so older ones go.
  prefix="${name// /-}"
  for old in "$out/$prefix"-*.zip; do
    [[ -f "$old" && "$old" != "$zip" ]] || continue
    # Influx-*.zip also matches Influx Preview's zips.
    [[ "$prefix" == Influx && "$(basename "$old")" == Influx-Preview-* ]] && continue
    rm -f "$old"
  done
  # The test Mac's installer (scripts/test-mac) takes each new zip from this
  # folder. Its files are kept current here for setup.sh to install from.
  mkdir -p "$out/test-mac"
  for f in setup.sh install-builds.sh; do
    cp "scripts/test-mac/$f" "$out/test-mac/.$f.new" && mv -f "$out/test-mac/.$f.new" "$out/test-mac/$f"
  done
  echo "$team" >"$out/test-mac/team"
  echo "done: $zip"
  heartbeat="$(cat "$out/influx-mac-heartbeat" 2>/dev/null || true)"
  if [[ -n "$heartbeat" ]]; then
    echo "the test Mac installs it on its own within a minute; result: $out/influx-mac-install-status.log (installer last ran $heartbeat)"
  else
    echo "the test Mac's installer has never run: on the test Mac, run test-mac/setup.sh from this folder once (private/device-builds.md)"
  fi
fi
