#!/usr/bin/env bash
# Names Influx Sync's server (ADR 0045) for an Xcode Cloud build of Influx.
# ci_post_clone.sh runs it; it must stay executable.
#
# Xcode Cloud builds a clean clone, where INFLUX_SYNC_SERVER is empty in
# every committed file. When the workflow has the environment variable
# INFLUX_SYNC_SERVER (a secret one), this writes it, for the Release
# configuration only, to Configs/Sync.local.xcconfig, which is gitignored
# and which Configs/Base.xcconfig includes when it is there. Debug, Test,
# Perf and Preview keep the empty default; Influx Preview gets its server on
# the xcodebuild command line (scripts/preview-testflight.sh), which still
# wins over this file.
#
# The value must be an https origin with no path, the rule
# preview-testflight.sh applies: https://sync.example.com, a port allowed.
# Anything else stops the build. The value is never printed: the log says
# only "set" or "unset".
#
#   ci_scripts/sync_server_config.sh [output file]
#
# The output file defaults to Configs/Sync.local.xcconfig in this checkout.
# Runs under macOS's bash 3.2.
set -euo pipefail

out="${1:-$(cd "$(dirname "$0")/.." && pwd)/Configs/Sync.local.xcconfig}"
server="${INFLUX_SYNC_SERVER:-}"

if [[ -z "$server" ]]; then
  echo "ci_post_clone: Influx Sync server: unset"
  exit 0
fi
# An https origin and nothing else: a dotted host of letters, digits and
# hyphens, an optional port, no path, query, user or second line.
origin='^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+(:[0-9]{1,5})?$'
if [[ "$server" == *$'\n'* || "$server" == *$'\r'* || ! "$server" =~ $origin ]]; then
  echo "ci_post_clone: INFLUX_SYNC_SERVER must be an https origin with no path, such as https://sync.example.com; stopping" >&2
  exit 2
fi

# In an .xcconfig, // starts a comment, so the slashes are written with an
# empty $() between them, which Xcode expands to nothing.
tmp="$(mktemp "${out}.XXXXXX")"
{
  echo "// Written by ci_scripts/sync_server_config.sh on Xcode Cloud. Never commit it."
  printf '%s\n' "INFLUX_SYNC_SERVER[config=Release] = https:/\$()/${server#https://}"
} >"$tmp"
mv "$tmp" "$out"
echo "ci_post_clone: Influx Sync server: set"
