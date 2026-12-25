#!/usr/bin/env bash
# Builds Influx Preview (ADR 0042), or Influx itself, on this Mac from the
# checked-out commit, for TestFlight.
#
# Influx Preview is the staging build, for internal testers. scripts/ship.sh
# runs this for each merge, from a clean worktree of main's newest commit; run
# it by hand only to try a branch on a device before it merges:
#
#   scripts/preview-testflight.sh           build, upload and wait for both
#                                           platforms
#   scripts/preview-testflight.sh --print   the commands, one per line,
#                                           without running them
#
# `--app influx`, which scripts/influx-testflight.sh passes, makes Influx PROD
# the same way. scripts/ship.sh prod runs that one too, and only when the
# maintainer asks for a PROD build:
#
#   scripts/influx-testflight.sh            archive both platforms and export
#                                           them here, signed for App Store
#                                           Connect; nothing is uploaded
#   scripts/influx-testflight.sh --upload   archive, upload and wait for both
#                                           platforms; only from a commit on
#                                           origin/main
#   --print with either                     the commands, without running them
#
# It needs Xcode signed in to the team's account, which signs and uploads
# (automatic signing; no key or certificate is read from a file), and the
# App Store Connect key that scripts/testflight.mjs uses, to follow the
# upload and, for Influx, to number the build. The working tree must be
# clean, so the build is its commit.
#
# Influx Preview's build number is the UTC minute (YYMMDDHHMM), the same for
# both platforms: unique and rising without asking App Store Connect.
# INFLUX_PREVIEW_BUILD names one already taken, so that scripts/ship.sh can
# record the build under it.
# Influx's is the first integer of its highest build in TestFlight and the
# UTC minute, such as 55.2612180317: above Xcode Cloud's build 55 and below
# its build 56 (scripts/build-number.mjs). It is read from TestFlight before
# anything is built, and nothing is built when it would not be the highest.
#
# The version is worked out too (scripts/app-version.py, ADR 0061): the last
# one tagged, moved by the change notes added since. Both apps are built with
# it. Once both of Influx's builds are in TestFlight, the commit is tagged
# with it; an export, or Influx Preview, tags nothing. The public copy has no
# such script, and builds with the version in project.yml.
#
# Before the archives of either app, this does what Xcode Cloud's post-clone
# hook does (ci_scripts/ci_post_clone.sh): it copies Package.resolved into the
# generated project, and the archives then build from those pins alone
# (-disableAutomaticPackageResolution), so what is tried in Influx Preview is
# what Influx PROD is built from. Influx's archives are exported for
# App Store Connect, as Xcode Cloud's are, so a build can go on to public
# testers (scripts/testflight.mjs submit); Influx Preview's are for internal
# testing only.
#
# INFLUX_XCODEBUILD, in the environment or in ~/.config/influx/devices.conf,
# names a wrapper to run in place of `xcodebuild`, as in scripts/verify.sh.
# Without it, INFLUX_LOCAL_XCODEBUILD does, the name
# scripts/local-device-build.sh reads: a machine that names a wrapper under
# either never gets a bare `xcodebuild` here. That one is written for a
# build whose products must outlive the wrapper, which an archive does not
# need, so a machine where the two would differ names INFLUX_XCODEBUILD too.
# `--print` is for a session that may only start a build as a command of its
# own: it runs each printed line itself, in order. INFLUX_PREVIEW_OUT names
# the folder for Influx Preview's archives, and INFLUX_TESTFLIGHT_OUT the
# folder for Influx's archives and exports (default: a new one under TMPDIR).
# macOS clears that one after a few days, so scripts/keep-symbols.sh keeps an
# uploaded build's symbols elsewhere for 30 days.
#
# INFLUX_SYNC_SERVER, in the environment or in devices.conf (the environment
# wins, as for INFLUX_XCODEBUILD), names Influx Sync's server for this build
# (ADR 0045), as an https origin: https://sync.example.com, a port allowed,
# no path. Both archives then carry it; without it they name no server, as
# every committed file does. The address is never written in the
# repository: keep it in devices.conf or the environment. For Influx it
# stands in for the Xcode Cloud workflow's variable of the same name, and
# the run says only whether it is set. INFLUX_PREMIUM=off, for Influx only,
# builds it with no server and no subscription, whatever devices.conf says:
# the app then has no Influx Premium and never mentions it, as the Mac
# download (ADR 0062).
#
# Its subscription (ADR 0051) is named the same way, for each app on its own,
# so that Influx Preview can sell it before Influx does. The product is
# INFLUX_PREVIEW_SYNC_PRODUCT for Influx Preview and
# INFLUX_RELEASE_SYNC_PRODUCT for Influx, each the App Store's product ID.
# The terms of use and the privacy policy are INFLUX_SYNC_TERMS and
# INFLUX_SYNC_PRIVACY for both, each an https page. A build that names a
# product names the server and both pages too, or nothing is built: without
# them it would show a subscription nobody can buy. With no product, neither
# the product nor the pages reach the build, and it sells nothing.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
  echo "usage: scripts/preview-testflight.sh [--print] | scripts/influx-testflight.sh [--upload] [--print]" >&2
  exit 2
}
app=preview upload=0 print=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) [[ "${2:-}" == preview || "${2:-}" == influx ]] || usage; app="$2"; shift 2 ;;
    --upload) upload=1; shift ;;
    --print) print=1; shift ;;
    *) usage ;;
  esac
done
if [[ "$app" == influx ]]; then
  me=influx-testflight name="Influx" scheme=Influx
else
  # Influx Preview is always uploaded; the switch is Influx's.
  [[ "$upload" == 0 ]] || usage
  me=preview-testflight name="Influx Preview" scheme=InfluxPreview upload=1
fi

# devices.conf; ~/.config/flux is its older home.
devices_env="${INFLUX_DEVICES_ENV:-}"
if [[ -z "$devices_env" ]]; then
  devices_env="$HOME/.config/influx/devices.conf"
  [[ -f "$devices_env" ]] || devices_env="$HOME/.config/flux/devices.conf"
fi
env_xcodebuild="${INFLUX_XCODEBUILD:-}"
env_sync_server="${INFLUX_SYNC_SERVER:-}"
if [[ "$app" == influx ]]; then product_name=INFLUX_RELEASE_SYNC_PRODUCT; else product_name=INFLUX_PREVIEW_SYNC_PRODUCT; fi
env_sync_product="${!product_name:-}" env_sync_terms="${INFLUX_SYNC_TERMS:-}" env_sync_privacy="${INFLUX_SYNC_PRIVACY:-}"
# shellcheck source=/dev/null
[[ -f "$devices_env" ]] && source "$devices_env"
read -r -a xcodebuild_cmd <<<"${env_xcodebuild:-${INFLUX_XCODEBUILD:-${INFLUX_LOCAL_XCODEBUILD:-xcodebuild}}}"
sync_server="${env_sync_server:-${INFLUX_SYNC_SERVER:-}}"
case "${INFLUX_PREMIUM:-}" in
  "") ;;
  off)
    if [[ "$app" != influx ]]; then
      echo "$me: INFLUX_PREMIUM=off is for Influx; Influx Preview has a switch in Settings" >&2
      exit 2
    fi
    sync_server="" ;;
  *) echo "$me: INFLUX_PREMIUM can only be off" >&2; exit 2 ;;
esac
# An https origin and nothing else: a dotted host of letters, digits and
# hyphens, an optional port, no path, query or user.
if [[ -n "$sync_server" && ! "$sync_server" =~ ^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+(:[0-9]{1,5})?$ ]]; then
  echo "$me: INFLUX_SYNC_SERVER must be an https origin with no path, such as https://sync.example.com" >&2
  exit 2
fi
sync_setting=()
[[ -n "$sync_server" ]] && sync_setting=("INFLUX_SYNC_SERVER=$sync_server")

sync_product="${env_sync_product:-${!product_name:-}}"
sync_terms="${env_sync_terms:-${INFLUX_SYNC_TERMS:-}}"
sync_privacy="${env_sync_privacy:-${INFLUX_SYNC_PRIVACY:-}}"
# With no server there is nothing to sell.
if [[ "${INFLUX_PREMIUM:-}" == off ]]; then sync_product=""; fi
if [[ -n "$sync_product" ]]; then
  if [[ ! "$sync_product" =~ ^[A-Za-z0-9._]{1,100}$ ]]; then
    echo "$me: $product_name must be an App Store product ID, such as com.example.app.monthly" >&2
    exit 2
  fi
  if [[ -z "$sync_server" ]]; then
    echo "$me: $product_name names a subscription, but no INFLUX_SYNC_SERVER serves it" >&2
    exit 2
  fi
  # An https page: a dotted host and a path, with no query, user or port.
  page='^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+(/[A-Za-z0-9._~-]+)+/?$'
  if [[ ! "$sync_terms" =~ $page || ! "$sync_privacy" =~ $page ]]; then
    echo "$me: a build that sells a subscription needs INFLUX_SYNC_TERMS and INFLUX_SYNC_PRIVACY, each an https page such as https://example.com/terms" >&2
    exit 2
  fi
  sync_setting+=("INFLUX_SYNC_PRODUCT=$sync_product" "INFLUX_SYNC_TERMS=$sync_terms" "INFLUX_SYNC_PRIVACY=$sync_privacy")
fi

if [[ -n "$(git status --porcelain)" ]]; then
  echo "$me: the working tree has changes; commit them first, so the build is its commit" >&2
  exit 2
fi
# What the testers of Influx run is what main has; a commit that is not
# there yet goes out as Influx Preview.
if [[ "$app" == influx && "$upload" == 1 ]] && ! git merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
  echo "$me: Influx is uploaded only from a commit on origin/main, and this one is not there (fetch, or merge it first)" >&2
  exit 2
fi
commit="$(git rev-parse --short=7 HEAD)"
tmp="${TMPDIR:-/tmp}"
# Asked before the build number and outside the commands below, so that
# nothing is built without a version.
version="" version_setting=()
if [[ -f scripts/app-version.py ]]; then
  if ! version="$(python3 scripts/app-version.py next)" || [[ -z "$version" ]]; then
    echo "$me: no version for $name, so nothing was built" >&2
    exit 1
  fi
  version_setting=("MARKETING_VERSION=$version")
fi
if [[ "$app" == influx ]]; then
  # Asked here, not among the commands below, so that nothing is built when
  # there is no number above the highest one.
  if ! build="$("$PWD/scripts/testflight.mjs" next-build)" || [[ -z "$build" ]]; then
    echo "$me: no build number for Influx, so nothing was built" >&2
    exit 1
  fi
  out="${INFLUX_TESTFLIGHT_OUT:-${tmp%/}/influx-testflight-$build}"
  if [[ "$upload" == 1 ]]; then options=InfluxUpload.plist; else options=InfluxExport.plist; fi
else
  build="${INFLUX_PREVIEW_BUILD:-$(date -u +%y%m%d%H%M)}"
  if [[ ! "$build" =~ ^[0-9]{10}$ ]]; then
    echo "$me: INFLUX_PREVIEW_BUILD must be a UTC minute, YYMMDDHHMM" >&2
    exit 2
  fi
  out="${INFLUX_PREVIEW_OUT:-${tmp%/}/influx-preview-$build}"
  options=PreviewUpload.plist
fi
out="${out%/}"

archive() { # scheme, platform
  printf '%q ' "${xcodebuild_cmd[@]}" -project "$PWD/Influx.xcodeproj" -scheme "$1" \
    -destination "generic/platform=$2" -archivePath "$out/$1.xcarchive" -allowProvisioningUpdates \
    -disableAutomaticPackageResolution \
    ${version_setting[@]+"${version_setting[@]}"} "CURRENT_PROJECT_VERSION=$build" "INFLUX_COMMIT=$commit" ${sync_setting[@]+"${sync_setting[@]}"} archive
  echo
}
# Xcode packages the app with `rsync` from the PATH, and only Apple's takes
# the options it passes: with another first (Homebrew's), the export ends in
# "Copy failed". So the export runs with the system's tools first, and the
# rest of the PATH after them, where a wrapper named in INFLUX_XCODEBUILD and
# whatever it runs are still found. The options file says whether the export
# is uploaded or kept in the folder.
distribute() { # scheme
  printf '%q ' env "PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH" "${xcodebuild_cmd[@]}" -exportArchive -archivePath "$out/$1.xcarchive" -exportPath "$out/$1" \
    -exportOptionsPlist "$PWD/Configs/$options" -allowProvisioningUpdates
  echo
}
commands() {
  if [[ "$app" == preview ]]; then
    # First, so a missing app record or key stops it before anything is built,
    # and so the builds have a group to go to: it changes nothing when the
    # group and its testers are there already. Influx's own group is the one
    # it copies from, and the build number above has asked for the key.
    printf '%q ' "$PWD/scripts/testflight.mjs" preview-setup; echo
  fi
  printf '%q ' xcodegen generate --spec "$PWD/project.yml"; echo
  # The pins, where Xcode reads them: inside the generated project, which
  # git can't carry.
  local swiftpm="$PWD/Influx.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
  printf '%q ' mkdir -p "$swiftpm"; echo
  printf '%q ' cp "$PWD/Package.resolved" "$swiftpm/Package.resolved"; echo
  archive "$scheme-iOS" iOS
  archive "$scheme-macOS" macOS
  if [[ "$upload" == 1 ]]; then
    # Before the upload, so no build reaches a device without its symbols.
    printf '%q ' "$PWD/scripts/keep-symbols.sh" "$build" "$out/$scheme-iOS.xcarchive" "$out/$scheme-macOS.xcarchive"; echo
  fi
  distribute "$scheme-iOS"
  distribute "$scheme-macOS"
  if [[ "$app" == preview ]]; then
    printf '%q ' "$PWD/scripts/testflight.mjs" preview-wait "$build"; echo
  elif [[ "$upload" == 1 ]]; then
    printf '%q ' "$PWD/scripts/testflight.mjs" upload-wait "$build"; echo
    if [[ -n "$version" ]]; then
      # Last, so a version is used up only by a build that testers can get.
      printf '%q ' python3 "$PWD/scripts/app-version.py" tag --version "$version" --build "$build" --ref "$commit"; echo
    fi
  fi
}

if [[ "$print" == 1 ]]; then
  commands
  exit 0
fi
echo "$me: $name ${version:-with no version of its own} ($build) from $commit, archives in $out"
if [[ "$app" == influx ]]; then
  if [[ -n "$sync_server" ]]; then echo "$me: Influx Sync server: set"; else echo "$me: Influx Sync server: unset"; fi
  if [[ -n "$sync_product" ]]; then echo "$me: Influx Premium: on sale in this build"; else echo "$me: Influx Premium: not on sale in this build"; fi
  if [[ "$upload" == 1 ]]; then echo "$me: both builds go to TestFlight"; else echo "$me: nothing is uploaded; pass --upload to send the builds to TestFlight"; fi
fi
while IFS= read -r line; do
  echo "+ $line"
  eval "$line"
done < <(commands)
if [[ "$app" == influx && "$upload" == 0 ]]; then
  echo "$me: exported, not uploaded: $out/$scheme-iOS and $out/$scheme-macOS"
fi
