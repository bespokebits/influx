#!/usr/bin/env bash
# Local baseline. On Linux: the repository rules, the pins and InfluxKit in
# the pinned Swift image. On a Mac it also generates the Xcode project and
# runs both app schemes' tests.
#
#   scripts/verify.sh                 every step
#   scripts/verify.sh rules           the repository rules and the pins
#   scripts/verify.sh package         InfluxKit's build and tests, and the
#                                     sync server's where the checkout has
#                                     it (server/sync-server)
#   scripts/verify.sh apps            both app schemes' tests (Mac only)
#   scripts/verify.sh apps --print    the project generation, its package
#                                     pins and the two app-test commands,
#                                     one per line, without running them
#
# A build machine that must run Xcode through a wrapper names it once, in the
# environment or in ~/.config/influx/devices.conf (a local file of IDs and
# paths, never committed, no secrets):
#   INFLUX_XCODEBUILD       the command to run in place of `xcodebuild`, with
#                           any arguments of its own, split on spaces;
#                           without it INFLUX_LOCAL_XCODEBUILD does, as in
#                           scripts/preview-testflight.sh
#   INFLUX_SIMULATOR_UDID   the iOS simulator to test on, by UDID; without it
#                           the simulator is chosen by name (INFLUX_SIMULATOR,
#                           default iPhone 18 Pro)
# A wrapper whose second word is xcodebuild starts and stops its own simulator.
# Otherwise this script waits for the simulator to boot before testing and
# shuts it down if it started it.
# `apps --print` is for a session that may only start a build as a command
# of its own: it runs each printed line itself, in order, so what it runs is
# still what this script names. The first lines generate Influx.xcodeproj,
# which is never committed, and copy Package.resolved into it, so the two
# tests after them work from a clean checkout and use the packages the
# archives are built from. They don't pass the archives'
# -disableAutomaticPackageResolution: a build machine may let a session run
# only a test command it knows, and Xcode keeps to pins that fit, which
# scripts/check-swift-pins.py makes sure of.
# The lines have no quotes when a UDID is set.
set -euo pipefail
cd "$(dirname "$0")/.."

# devices.conf; ~/.config/flux is its older home.
devices_env="${INFLUX_DEVICES_ENV:-${FLUX_DEVICES_ENV:-}}"
if [[ -z "$devices_env" ]]; then
  devices_env="$HOME/.config/influx/devices.conf"
  [[ -f "$devices_env" ]] || devices_env="$HOME/.config/flux/devices.conf"
fi
# The environment wins over the file, for every name this script reads.
env_xcodebuild="${INFLUX_XCODEBUILD:-}"
env_simulator_udid="${INFLUX_SIMULATOR_UDID:-}"
env_simulator="${INFLUX_SIMULATOR:-${FLUX_SIMULATOR:-}}"
# shellcheck source=/dev/null
[[ -f "$devices_env" ]] && source "$devices_env"
read -r -a xcodebuild_cmd <<<"${env_xcodebuild:-${INFLUX_XCODEBUILD:-${INFLUX_LOCAL_XCODEBUILD:-xcodebuild}}}"
simulator_udid="${env_simulator_udid:-${INFLUX_SIMULATOR_UDID:-}}"
simulator_name="${env_simulator:-${INFLUX_SIMULATOR:-${FLUX_SIMULATOR:-iPhone 18 Pro}}}"
if [[ -n "$simulator_udid" ]]; then
  ios_destination="id=$simulator_udid"
  simulator="$simulator_udid"
else
  ios_destination="platform=iOS Simulator,name=$simulator_name"
  simulator="$simulator_name"
fi

# Each scheme tests only its own unit-test targets; naming them keeps the
# command the same whether the scheme or this script chooses. The iOS one has
# two: InfluxStoreKitSetup-iOS runs first and readies the simulator.
mac_tests=("${xcodebuild_cmd[@]}" -project "$PWD/Influx.xcodeproj" -scheme Influx-macOS
  -destination platform=macOS -only-testing:InfluxTests-macOS test)
managed_simulator=false
if [[ "${xcodebuild_cmd[1]:-}" == xcodebuild ]]; then
  managed_simulator=true
fi
ios_tests=("${xcodebuild_cmd[@]}" -project "$PWD/Influx.xcodeproj" -scheme Influx-iOS
  -destination "$ios_destination" -only-testing:InfluxStoreKitSetup-iOS
  -only-testing:InfluxTests-iOS test)
start_simulator=(xcrun simctl bootstatus "$simulator" -b)
stop_simulator=(xcrun simctl shutdown "$simulator")
# Where Xcode reads the pins: inside the generated project.
swiftpm="$PWD/Influx.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"

sync_server=server/sync-server

rules() {
  if [ -x scripts/check-template.sh ]; then scripts/check-template.sh; fi
  python3 scripts/test_check_publication.py
  python3 -B scripts/test_check_swift_pins.py
  # The watch helper is private and absent from the public mirror.
  if [ -f scripts/sync-watch.py ]; then python3 scripts/test_sync_watch.py; fi
  # So are the version script and its change notes (ADR 0061).
  if [ -f scripts/app-version.py ]; then python3 scripts/app-version.py check; fi
  if [ -f scripts/ship.sh ]; then python3 scripts/test_ship.py; fi
  # And the Mac download's scripts (ADR 0062).
  if [ -d private/direct-mac ]; then python3 private/direct-mac/test_direct_mac.py; fi
  python3 scripts/test_device_install_queue.py
  python3 scripts/test_test_mac_install.py
  python3 scripts/test_sync_server_config.py
  python3 scripts/test_testflight_build.py
  python3 scripts/test_keep_symbols.py
  node --test scripts/test_xcode_cloud_lane.mjs scripts/test_build_number.mjs scripts/test_bluesky_scopes.mjs \
    scripts/test_bluesky_scope_proof.mjs scripts/test_app_capabilities.mjs scripts/test_diagnostics.mjs \
    scripts/test_testflight.mjs
  # Private too, as the public copy sells nothing.
  if [ -d private/app-store ]; then node --test private/app-store/test_app_store_subscription.mjs private/app-store/screenshots/test_collect.mjs; fi
  python3 scripts/check-publication.py
  python3 scripts/check-swift-pins.py --offline --package InfluxKit --copy Package.resolved
  # The public copy has no sync server.
  if [ -f "$sync_server/Package.swift" ]; then
    python3 scripts/check-swift-pins.py --offline --package "$sync_server"
  fi
}

package() {
  local dirs=(InfluxKit)
  # The public copy has no sync server.
  if [ -f "$sync_server/Package.swift" ]; then dirs+=("$sync_server"); fi
  for dir in "${dirs[@]}"; do
    if command -v swift >/dev/null 2>&1; then
      (cd "$dir" && swift build --build-tests && swift test)
    else
      echo "swift not found; running the Linux container build of $dir instead"
      PACKAGE_DIR="$dir" APT_PACKAGES=libsqlite3-dev scripts/swift-linux-test.sh
    fi
  done
}

apps() {
  if [ "$(uname)" != Darwin ]; then
    echo "the app schemes need a Mac; skipped"
    return 0
  fi
  local running code=0
  if ! $managed_simulator; then
    running="$(xcrun simctl list devices booted)"
    # Preserve a simulator that another run started.
    if grep -qF "    $simulator (" <<<"$running" || grep -qF "($simulator)" <<<"$running"; then stop_simulator=(); fi
  fi
  if [ "${1:-}" = --print ]; then
    # %q quotes only what needs it, so a line can be pasted as it is.
    printf '%q ' xcodegen generate --spec "$PWD/project.yml"; echo
    printf '%q ' mkdir -p "$swiftpm"; echo
    printf '%q ' cp "$PWD/Package.resolved" "$swiftpm/Package.resolved"; echo
    printf '%q ' "${mac_tests[@]}"; echo
    if ! $managed_simulator; then printf '%q ' "${start_simulator[@]}"; echo; fi
    printf '%q ' "${ios_tests[@]}"; echo
    if ! $managed_simulator && [ "${#stop_simulator[@]}" -gt 0 ]; then printf '%q ' "${stop_simulator[@]}"; echo; fi
    return 0
  fi
  xcodegen generate
  mkdir -p "$swiftpm"
  cp Package.resolved "$swiftpm/Package.resolved"
  pretty() { if command -v xcbeautify >/dev/null 2>&1; then xcbeautify; else cat; fi; }
  "${mac_tests[@]}" | pretty
  if ! $managed_simulator; then "${start_simulator[@]}"; fi
  "${ios_tests[@]}" | pretty || code=$?
  if ! $managed_simulator && [ "${#stop_simulator[@]}" -gt 0 ]; then "${stop_simulator[@]}" || true; fi
  return "$code"
}

case "${1:-all}" in
  all) rules; package; apps ;;
  rules) rules ;;
  package) package ;;
  apps) apps "${2:-}" ;;
  *) echo "usage: scripts/verify.sh [rules|package|apps [--print]]" >&2; exit 2 ;;
esac
