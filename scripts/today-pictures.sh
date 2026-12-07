#!/usr/bin/env bash
# Freshness check and on-demand Mac capture refresh for Influx's real-app Today
# renders (`docs/design/today/`).
#
# Capture rules:
#   - Mac renders run strictly in-process (never CGWindowList/ScreenCaptureKit/screencapture).
#   - iOS whole-screen renders run offline on the simulator with `-InfluxSeedTimeline YES`.
#   - Reuses INFLUX_XCODEBUILD, INFLUX_SIMULATOR_UDID, and ~/.config/influx/devices.conf (matching scripts/verify.sh).
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

cmd="${1:-check}"
shift || true

case "$cmd" in
  check|export-tokens|ui-hash|import)
    exec node scripts/today-pictures.mjs "$cmd" "$@"
    ;;
  refresh)
    if [ "$(uname -s)" != "Darwin" ]; then
      echo "ERROR: scripts/today-pictures.sh refresh requires macOS with Xcode." >&2
      exit 1
    fi

    # Load local build-host configuration the same way scripts/verify.sh does;
    # environment variables always take precedence over devices.conf.
    devices_env="${INFLUX_DEVICES_ENV:-${FLUX_DEVICES_ENV:-}}"
    if [[ -z "$devices_env" ]]; then
      devices_env="$HOME/.config/influx/devices.conf"
      [[ -f "$devices_env" ]] || devices_env="$HOME/.config/flux/devices.conf"
    fi
    env_xcodebuild="${INFLUX_XCODEBUILD:-}"
    env_simulator_udid="${INFLUX_SIMULATOR_UDID:-}"
    env_simulator="${INFLUX_SIMULATOR:-${FLUX_SIMULATOR:-}}"
    # shellcheck source=/dev/null
    [[ -f "$devices_env" ]] && source "$devices_env"
    read -r -a xcodebuild_cmd <<<"${env_xcodebuild:-${INFLUX_XCODEBUILD:-xcodebuild}}"
    configured_simulator_udid="${env_simulator_udid:-${INFLUX_SIMULATOR_UDID:-}}"
    configured_simulator_name="${env_simulator:-${INFLUX_SIMULATOR:-${FLUX_SIMULATOR:-}}}"

    IOS_SRC="docs/design/today/capture/TodayTourTests.swift"
    IOS_DST="InfluxUITests/TodayTourTests.swift"
    MAC_SRC="docs/design/today/capture/TodayPictures.swift"
    MAC_DST="InfluxTests/TodayPictures.swift"
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/influx-today-capture.XXXXXXXX")"

    cleanup() {
      rm -f "$IOS_DST" "$MAC_DST"
      rm -rf "$TMP_DIR"
      if [ -f "project.yml" ] && command -v xcodegen >/dev/null 2>&1; then
        xcodegen generate --quiet || true
      fi
    }
    trap cleanup EXIT

    [ -f "$IOS_SRC" ] && cp "$IOS_SRC" "$IOS_DST"
    [ -f "$MAC_SRC" ] && cp "$MAC_SRC" "$MAC_DST"
    xcodegen generate

    run_xcodebuild() {
      local owner="$1"
      shift
      if [[ "${xcodebuild_cmd[0]}" == "xcodebuild" && "${#xcodebuild_cmd[@]}" -eq 1 ]]; then
        xcodebuild -resultBundlePath "$TMP_DIR/${owner}.xcresult" "$@"
      else
        "${xcodebuild_cmd[@]}" "$@"
      fi
    }

    extract_bundle() {
      local log_file="$1"
      local fallback="$2"
      local found
      found="$(grep -Eo '/[^[:space:]]+\.xcresult' "$log_file" | tail -n 1 || true)"
      if [ -n "$found" ] && [ -d "$found" ]; then
        printf '%s\n' "$found"
      elif [ -d "$fallback" ]; then
        printf '%s\n' "$fallback"
      else
        echo "ERROR: could not locate .xcresult bundle from $log_file" >&2
        exit 1
      fi
    }

    IMPORT_ARGS=()

    if [ -f "$MAC_DST" ]; then
      MAC_LOG="$TMP_DIR/mac.log"
      run_xcodebuild "influx-today-mac" \
        -project "$ROOT/Influx.xcodeproj" \
        -scheme Influx-macOS \
        -configuration Test \
        -destination platform=macOS,arch=arm64 \
        -only-testing:InfluxTests-macOS/TodayPictures \
        test | tee "$MAC_LOG"
      MAC_BUNDLE="$(extract_bundle "$MAC_LOG" "$TMP_DIR/influx-today-mac.xcresult")"
      mkdir -p "$TMP_DIR/mac-out"
      xcrun xcresulttool export attachments --path "$MAC_BUNDLE" --output-path "$TMP_DIR/mac-out"
      IMPORT_ARGS+=(--mac "$TMP_DIR/mac-out" --mac-device "macOS $(sw_vers -productVersion)")
    fi

    if [ -f "$IOS_DST" ]; then
      SIM_UDID="${configured_simulator_udid:-$(SIM_NAME="$configured_simulator_name" xcrun simctl list devices available -j | node -e '
        const data = JSON.parse(require("fs").readFileSync(0, "utf8"));
        const wantName = process.env.SIM_NAME || "";
        const entries = Object.entries(data.devices || {})
          .filter(([rt]) => rt.includes("iOS"))
          .sort(([a], [b]) => b.localeCompare(a));
        if (wantName) {
          for (const [, devs] of entries) {
            const exact = devs.find(d => d.isAvailable && d.name === wantName);
            if (exact) { console.log(exact.udid); process.exit(0); }
          }
        }
        for (const [, devs] of entries) {
          const found = devs.find(d => d.isAvailable && d.name.includes("iPhone"));
          if (found) { console.log(found.udid); process.exit(0); }
        }
        process.exit(1);
      ')}"
      xcrun simctl boot "$SIM_UDID" 2>/dev/null || true

      xcrun simctl ui "$SIM_UDID" appearance light
      IOS_LIGHT_LOG="$TMP_DIR/ios-light.log"
      run_xcodebuild "influx-today-ios-light" \
        -project "$ROOT/Influx.xcodeproj" \
        -scheme InfluxUITests-iOS \
        -configuration Test \
        -destination "id=${SIM_UDID}" \
        -only-testing:InfluxUITests-iOS/TodayTourTests/testCaptureLight \
        test | tee "$IOS_LIGHT_LOG"
      IOS_LIGHT_BUNDLE="$(extract_bundle "$IOS_LIGHT_LOG" "$TMP_DIR/influx-today-ios-light.xcresult")"
      mkdir -p "$TMP_DIR/ios-light-out"
      xcrun xcresulttool export attachments --path "$IOS_LIGHT_BUNDLE" --output-path "$TMP_DIR/ios-light-out"

      xcrun simctl ui "$SIM_UDID" appearance dark
      IOS_DARK_LOG="$TMP_DIR/ios-dark.log"
      run_xcodebuild "influx-today-ios-dark" \
        -project "$ROOT/Influx.xcodeproj" \
        -scheme InfluxUITests-iOS \
        -configuration Test \
        -destination "id=${SIM_UDID}" \
        -only-testing:InfluxUITests-iOS/TodayTourTests/testCaptureDark \
        test | tee "$IOS_DARK_LOG"
      IOS_DARK_BUNDLE="$(extract_bundle "$IOS_DARK_LOG" "$TMP_DIR/influx-today-ios-dark.xcresult")"
      mkdir -p "$TMP_DIR/ios-dark-out"
      xcrun xcresulttool export attachments --path "$IOS_DARK_BUNDLE" --output-path "$TMP_DIR/ios-dark-out"

      xcrun simctl ui "$SIM_UDID" appearance light || true
      IMPORT_ARGS+=(--ios "$TMP_DIR/ios-light-out,$TMP_DIR/ios-dark-out" --ios-device "iOS Simulator")
    fi

    XCODE_VER="$(xcodebuild -version | tr '\n' ' ' | sed 's/  */ /g; s/ $//')"
    node scripts/today-pictures.mjs import "${IMPORT_ARGS[@]}" --xcode "$XCODE_VER"
    ;;
  *)
    echo "Usage: scripts/today-pictures.sh <check|export-tokens|refresh|ui-hash|import>" >&2
    exit 2
    ;;
esac
