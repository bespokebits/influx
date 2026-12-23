#!/usr/bin/env bash
# Builds Influx PROD on this Mac from the checked-out commit, signed for App
# Store Connect, without Xcode Cloud (private/device-builds.md). To ship it, run
# scripts/ship.sh prod, which builds from an Influx Preview build's commit:
#
#   scripts/influx-testflight.sh            archive and export both platforms
#                                           here; nothing is uploaded
#   scripts/influx-testflight.sh --upload   archive, upload to TestFlight and
#                                           wait for both platforms
#   --print with either                     the commands, without running them
#
# It is scripts/preview-testflight.sh building the other app; that script's
# header says what it needs, how the build is numbered and what it reads.
set -euo pipefail
exec "$(dirname "$0")/preview-testflight.sh" --app influx "$@"
