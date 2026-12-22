#!/bin/sh
# Xcode Cloud post-clone hook. Must stay executable and live in ci_scripts/
# next to the generated Influx.xcodeproj.
#
# Influx.xcodeproj is gitignored; XcodeGen generates it from project.yml. This
# runs after Xcode Cloud clones the repo and before it opens the project.
set -e

# A direct release download is faster than Homebrew on Xcode Cloud agents.
# The version is pinned for reproducible builds, and the download by its
# SHA-256: this binary generates the project that is built, signed and sent
# to TestFlight, and a release's file can be replaced after it is published.
# To move to another version, change both lines together; the digest is the
# one GitHub lists for the release's xcodegen.zip.
XCODEGEN_VERSION="2.44.1"
XCODEGEN_SHA256="a2e905fb68446e9bb4008cdfe2e13e3f176d0cbcca828b71770f8e53fca91b73"
curl -fsSL \
  --retry 5 \
  --retry-all-errors \
  --retry-delay 5 \
  --connect-timeout 20 \
  --max-time 180 \
  -o /tmp/xcodegen.zip \
  "https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"
# Two spaces between the digest and the name, as shasum reads a check line.
if ! echo "${XCODEGEN_SHA256}  /tmp/xcodegen.zip" | shasum -a 256 -c - >/dev/null; then
  echo "ci_post_clone: xcodegen.zip is not the pinned ${XCODEGEN_VERSION} download; stopping" >&2
  exit 1
fi
unzip -q /tmp/xcodegen.zip -d /tmp/xcodegen

cd "$CI_PRIMARY_REPOSITORY_PATH"

# Influx Sync's server for a Release build, from the workflow's secret
# environment variable INFLUX_SYNC_SERVER when it has one (ADR 0045). The
# address is written only to a gitignored xcconfig and never printed.
ci_scripts/sync_server_config.sh

# The version (ADR 0061). scripts/preview-testflight.sh passes it to its
# archives; an Xcode Cloud build can be given it only in project.yml. Without
# it the build is still made, as 0.0.0, which TestFlight sorts below every
# real one. The public copy has no such script.
if [ -f scripts/app-version.py ]; then
  if version="$(python3 scripts/app-version.py next)" && [ -n "$version" ]; then
    sed "s/^\( *MARKETING_VERSION: \)\"0\.0\.0\"\$/\1\"$version\"/" project.yml > /tmp/project.yml
    cat /tmp/project.yml > project.yml
    echo "ci_post_clone: version $version"
  else
    echo "ci_post_clone: no version could be worked out; this build is 0.0.0" >&2
  fi
fi

/tmp/xcodegen/xcodegen/bin/xcodegen generate

# Xcode Cloud disables automatic SwiftPM resolution and needs Package.resolved
# inside the generated workspace, where git cannot carry it. The root
# Package.resolved is a copy of InfluxKit/Package.resolved (swift-pins checks
# that they match); copy it into place once InfluxKit has dependencies.
if [ -f Package.resolved ]; then
  SWIFTPM_DIR="Influx.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
  mkdir -p "$SWIFTPM_DIR"
  cp Package.resolved "$SWIFTPM_DIR/Package.resolved"
fi

echo "ci_post_clone: generated Influx.xcodeproj (xcodegen ${XCODEGEN_VERSION})"
