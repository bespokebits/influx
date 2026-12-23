#!/usr/bin/env bash
# Keeps the symbols of a build that goes to TestFlight, for 30 days:
#
#   scripts/keep-symbols.sh <build number> <archive.xcarchive>...
#
# scripts/preview-testflight.sh runs it between the archives and the upload.
# The archives themselves are in the temp folder, which macOS clears after a
# few days. Their dSYMs turn the addresses in a crash or freeze report into
# function names and lines, no later build's can stand in for them, and App
# Store Connect has no dSYMs to download. Apple's own reports in Xcode use
# the symbols sent with the upload; the reports a test install keeps on its
# device (ADR 0056) need these. private/device-builds.md says how to read one.
#
# Each archive's dSYMs folder becomes <folder>/<build>/<scheme>.dSYMs.tar.gz.
# <folder> is INFLUX_SYMBOLS, or by default
# ~/Library/Application Support/influx-testflight/symbols. Builds kept there
# 30 days ago or more are then deleted; nothing without a build number for
# its name is touched.
#
# It fails, and so stops the build before it is uploaded, when an archive
# has no dSYMs.
set -euo pipefail

me="keep-symbols"
days=30
# Influx Preview's numbers are the minute alone (2612180317); Influx's have
# TestFlight's first integer ahead of it (55.2612180317).
number='^([0-9]+\.)?[0-9]{10}$'
if [[ $# -lt 2 || ! "$1" =~ $number ]]; then
  echo "usage: scripts/keep-symbols.sh <build number> <archive.xcarchive>..." >&2
  exit 2
fi
build="$1"
shift
keep="${INFLUX_SYMBOLS:-$HOME/Library/Application Support/influx-testflight/symbols}"

# All are checked before any is packed.
for archive in "$@"; do
  if ! compgen -G "$archive/dSYMs/*.dSYM" >/dev/null; then
    echo "$me: no dSYMs in $archive, so a crash of build $build could not be read" >&2
    exit 1
  fi
done

mkdir -p "$keep/$build"
partial=""
trap '[[ -z "$partial" ]] || rm -f "$partial"' EXIT
for archive in "$@"; do
  file="$keep/$build/$(basename "$archive" .xcarchive).dSYMs.tar.gz"
  # Under another name until it is whole, and without macOS's "._" files.
  partial="$file.partial"
  COPYFILE_DISABLE=1 tar -czf "$partial" -C "$archive" dSYMs
  mv -f "$partial" "$file"
  partial=""
  echo "$me: $file"
done

for old in "$keep"/*; do
  [[ -d "$old" && ! -L "$old" && "$(basename "$old")" =~ $number ]] || continue
  # find counts whole days, so +29 is 30 days or more.
  if [[ -n "$(find "$old" -maxdepth 0 -mtime "+$((days - 1))")" ]]; then
    rm -rf "$old"
    echo "$me: deleted the symbols of build $(basename "$old"), kept for $days days"
  fi
done
