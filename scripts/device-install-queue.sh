#!/usr/bin/env bash
# Keeps a local iPhone build until it is on the phone (private/device-builds.md).
# scripts/local-device-build.sh uses it; it can also be run on its own.
#
#   scripts/device-install-queue.sh stage <device> <bundle id> <app> <label>
#       Copies <app> out of the build folder, which gets cleaned up, and makes
#       it the build to install on <device> for that bundle ID. Builds queued
#       before it for the same device and bundle ID are dropped: only the
#       newest is worth installing. Prints the build's ID.
#   scripts/device-install-queue.sh wait <device> <bundle id> [--attempts N]
#       Installs the queued build, trying again every few minutes until it is
#       on the phone (no limit unless --attempts). It always installs the
#       newest queued build, so a build queued while it waits is the next one
#       it tries. One waiter per device and bundle ID: a second one leaves at
#       once. It retries only while the phone doesn't answer: if the phone
#       answers but the install fails (out of space, say), it stops with the
#       error and keeps the build. Exits 0 once nothing is left to install,
#       or when another waiter has it; 75 when --attempts ran out with the
#       phone still out of reach; 1 when the phone refused the build.
#   scripts/device-install-queue.sh resume <device> <bundle id>
#       Starts `wait` in the background, detached from this terminal, logging
#       to the queue's waiter.log. Use it after the build machine restarts.
#
# Each device and bundle ID has its own queue, so a queued Influx Preview
# build never replaces a queued Influx one. A build stays queued until it
# installs or a newer one replaces it; stopping a waiter keeps it.
#
# Environment:
#   INFLUX_LOCAL_BUILD_STATE   where queues live
#                              (default ~/.local/state/influx-local-build)
#   INFLUX_INSTALL_RETRY_SECONDS  pause between tries (default 120)
#   INFLUX_INSTALL_CMD         run as `<cmd> <device> <app>` in place of
#                              devicectl (for tests)
#   INFLUX_REACH_CMD           run as `<cmd> <device>` in place of asking
#                              devicectl whether the phone answers (for tests)
set -euo pipefail

usage() { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

state_root="${INFLUX_LOCAL_BUILD_STATE:-$HOME/.local/state/influx-local-build}"
retry="${INFLUX_INSTALL_RETRY_SECONDS:-120}"
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# Whether the phone answers at all, to tell "out of reach" from "refused".
reachable() {
  if [[ -n "${INFLUX_REACH_CMD:-}" ]]; then "$INFLUX_REACH_CMD" "$1" >/dev/null 2>&1
  else xcrun devicectl device info details --device "$1" --timeout 30 >/dev/null 2>&1; fi
}

say() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

# Sets dir to the queue for a device and bundle ID, each checked to be one
# safe path component. Not in a subshell, so a bad ID ends the script.
queue_dir() {
  local id
  for id in "$1" "$2"; do
    [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "device-install-queue: not a device or bundle ID: $id" >&2; exit 2; }
  done
  dir="$state_root/ios/$1/$2"
}

# Writes a file whole or not at all.
put() {
  local tmp
  tmp="$(mktemp "$(dirname "$1")/.put.XXXXXX")"
  if ! { printf '%s\n' "$2" >"$tmp" && mv -f "$tmp" "$1"; }; then rm -f "$tmp"; return 1; fi
}

# Both locks are flock(2) locks, taken by python3 on a descriptor this shell
# holds: the kernel drops one when the last copy of the descriptor closes,
# including when its holder is killed, so a lock never outlives its holder
# and nothing has to tell a stale lock from a live one.
flock_fd() {
  python3 -I -c 'import fcntl, sys
fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | (fcntl.LOCK_NB if sys.argv[2] == "try" else 0))' "$1" "$2" 2>/dev/null
}

# The queue's lock (descriptor 8), for the moments `current` and the builds
# change.
lock() {
  exec 8>>"$1/queue.lock"
  flock_fd 8 wait || { exec 8>&-; echo "device-install-queue: can't lock $1" >&2; return 1; }
}
unlock() { exec 8>&-; }

stage() {
  [[ $# -eq 4 ]] || usage
  local device="$1" bundle="$2" app="$3" label="$4" dir staging id old
  [[ -d "$app" ]] || { echo "device-install-queue: no app at $app" >&2; exit 1; }
  queue_dir "$device" "$bundle"
  mkdir -p "$dir/builds"
  staging="$(mktemp -d "$dir/builds/.staging.XXXXXX")"
  # ditto keeps an app bundle exactly; cp -RP is the same where there is no ditto.
  if command -v ditto >/dev/null; then ditto "$app" "$staging/$(basename "$app")" || { rm -rf "$staging"; exit 1; }
  else cp -RP "$app" "$staging/" || { rm -rf "$staging"; exit 1; }; fi
  put "$staging/label" "$label" || { rm -rf "$staging"; exit 1; }
  id="$(date -u +%Y%m%dT%H%M%SZ)-${staging##*.}"

  # Published under the lock, so two builds staged at once can't each delete
  # the other: a copy still in .staging.* is never touched here.
  lock "$dir" || { rm -rf "$staging"; exit 1; }
  mv "$staging" "$dir/builds/$id" || { unlock "$dir"; rm -rf "$staging"; exit 1; }
  put "$dir/current" "$id" || { unlock "$dir"; exit 1; }
  for old in "$dir"/builds/*; do
    [[ -d "$old" && "$(basename "$old")" != "$id" ]] && rm -rf "$old"
  done
  unlock "$dir"
  echo "$id"
}

wait_install() {
  [[ $# -ge 2 ]] || usage
  local device="$1" bundle="$2" attempts=0 dir tried=0 id app label log rc reason
  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --attempts) attempts="${2:?--attempts needs a number}"; shift 2 ;;
      *) usage ;;
    esac
  done
  queue_dir "$device" "$bundle"
  mkdir -p "$dir"

  # One waiter per queue: it holds the waiter lock (descriptor 9) for as long
  # as it runs.
  exec 9>>"$dir/waiter.lock"
  if ! flock_fd 9 try; then
    exec 9>&-
    say "another waiter is already installing for $device; it installs the newest build next"
    return 0
  fi

  while :; do
    id="$(cat "$dir/current" 2>/dev/null || true)"
    if [[ -z "$id" ]]; then
      [[ "$tried" -gt 0 ]] || say "nothing queued for $device ($bundle)"
      return 0
    fi
    app="$(find "$dir/builds/$id" -maxdepth 1 -name '*.app' -type d 2>/dev/null | head -n1)"
    label="$(cat "$dir/builds/$id/label" 2>/dev/null || echo "$id")"
    if [[ -z "$app" ]]; then
      # A newer build replaced this one between reading `current` and here.
      [[ "$(cat "$dir/current" 2>/dev/null || true)" == "$id" ]] || continue
      echo "device-install-queue: queued build $id has no app" >&2; return 1
    fi

    log="$(mktemp "$dir/.install-log.XXXXXX")"
    rc=0
    if [[ -n "${INFLUX_INSTALL_CMD:-}" ]]; then
      "$INFLUX_INSTALL_CMD" "$device" "$app" >"$log" 2>&1 || rc=$?
    else
      xcrun devicectl device install app --timeout 180 --device "$device" "$app" >"$log" 2>&1 || rc=$?
    fi
    tried=$((tried + 1))

    if [[ "$rc" == 0 ]]; then
      rm -f "$log"
      lock "$dir" || return 1
      # A build queued during the install stays for the next round.
      [[ "$(cat "$dir/current" 2>/dev/null || true)" == "$id" ]] && rm -f "$dir/current"
      rm -rf "${dir:?}/builds/$id"
      unlock "$dir"
      echo "done: $label is on the iPhone"
      continue
    fi

    reason="$(awk 'NF { l = $0 } END { print l }' "$log")"
    rm -f "$log"
    # A newer build replaced this one during the try: try that one now.
    [[ "$(cat "$dir/current" 2>/dev/null || true)" == "$id" ]] || continue
    if reachable "$device"; then
      say "the iPhone answered but did not install $label: $reason"
      echo "device-install-queue: $label stays queued; fix what the iPhone reported (if it hasn't been unlocked since it started, unlock it), then: $self resume $device $bundle" >&2
      return 1
    fi
    say "not installed yet (try $tried): $reason"
    if [[ "$attempts" -gt 0 && "$tried" -ge "$attempts" ]]; then return 75; fi
    say "keeping $label; trying again in ${retry}s"
    sleep "$retry"
  done
}

resume() {
  [[ $# -eq 2 ]] || usage
  local dir
  queue_dir "$1" "$2"
  mkdir -p "$dir"
  # Its own session, so it outlives the terminal or agent that started it.
  python3 -I -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' \
    /bin/bash "$self" wait "$1" "$2" </dev/null >>"$dir/waiter.log" 2>&1 &
  echo "waiting in the background; log: $dir/waiter.log"
}

case "${1:-}" in
  stage) shift; stage "$@" ;;
  wait) shift; wait_install "$@" ;;
  resume) shift; resume "$@" ;;
  *) usage ;;
esac
