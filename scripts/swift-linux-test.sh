#!/usr/bin/env bash
# Build and test a Swift package on Linux, exactly as CI's swift-linux and
# sync-server jobs do. Hosted and self-hosted Linux use the same official
# image, pinned by its multi-architecture digest (amd64, arm64).
# Bumping the image is a dependency change: the new digest must be at least
# 14 days old.
#
#   scripts/swift-linux-test.sh          builds the package and runs its tests
#   scripts/swift-linux-test.sh inputs   prints one hash over everything that
#                                        a run can read; the same hash means
#                                        the same result, so CI doesn't run it
#                                        twice. Needs no Docker.
#   scripts/swift-linux-test.sh image    prints the pinned image's name.
#   scripts/swift-linux-test.sh pack <file>, unpack <file>
#                                        packs KEEP_DIR without what the next
#                                        build doesn't read or links again in
#                                        seconds, which is about two thirds of
#                                        it, and unpacks it.
#
# Needs a running Docker daemon. The container reads the checkout read-only
# and builds a copy, which holds no macOS build and only the paths named in
# INPUTS. A package or test that reads another path fails here until the path
# is named, so the hash can't miss one.
#
#   PACKAGE_DIR   package directory relative to the repo root (default: .)
#   APT_PACKAGES  extra system packages the build needs, e.g. libsqlite3-dev
#   INPUTS        the paths the build and tests read, relative to the repo
#                 root (default: everything)
#   TIMED         a regular expression that matches the suites whose tests
#                 measure a time on the clock. They run by themselves, one
#                 at a time, after all the others have run side by side, one
#                 to a core. Without it every test runs one at a time.
#   KEEP_DIR      a folder that keeps the build for the next run (default:
#                 none, a build from nothing). Only files whose content
#                 changed are written there, so their times, which is what
#                 the build goes by, stay those of the build it holds.
set -euo pipefail

image="swift:6.4.0-noble@sha256:64bab762bc73a3fda6d9ebc559258bd6d7660c10a705bb25ecacad2f99d066f9"
repo="$(cd "$(dirname "$0")/.." && pwd)"
package_dir="${PACKAGE_DIR:-.}"
apt_packages="${APT_PACKAGES:-}"
inputs="${INPUTS:-.}"

if [ "${1:-}" = image ]; then
  echo "$image"
  exit 0
fi
if [ "${1:-}" = inputs ]; then
  cd "$repo"
  # This script too: it names the image and how the tests run.
  { printf '%s\n' "$package_dir" "$apt_packages" "$inputs" "${TIMED:-}"
    # shellcheck disable=SC2086 # a space-separated list of paths
    git ls-tree -r HEAD -- scripts/swift-linux-test.sh $inputs; } | sha256sum | cut -d' ' -f1
  exit 0
fi

if [ "${1:-}" = pack ]; then
  build="./$package_dir/.build"
  # Not the packages' whole history: the checkouts hold their files, and only
  # a new pin needs more. SQLiteCustom/src is GRDB's own copy of SQLite and
  # its test data, which only a build with another SQLite compiles.
  # Programs and libraries are linked from the object files, which stay.
  # --posix keeps the times to the nanosecond, which the build goes by.
  (cd "${KEEP_DIR:?}" && find "$build/out/Products" -type f \( -perm -u+x -o -name '*.a' \)) |
    tar --posix -C "$KEEP_DIR" --exclude="$build/repositories" --exclude=.git \
      --exclude="$build/out/ModuleCache.noindex" \
      --exclude="$build/checkouts/GRDB.swift/SQLiteCustom/src" \
      --exclude-from=- -cf "${2:?}" .
  exit 0
fi
if [ "${1:-}" = unpack ]; then
  mkdir -p "${KEEP_DIR:?}"
  tar -C "$KEEP_DIR" -xf "${2:?}"
  exit 0
fi

work=()
if [ -n "${KEEP_DIR:-}" ]; then
  mkdir -p "$KEEP_DIR"
  work=(-v "$(cd "$KEEP_DIR" && pwd):/work" -e BUILD_JOBS=2)
fi

docker run --rm -v "$repo:/repo:ro" ${work[@]+"${work[@]}"} -e PACKAGE_DIR="$package_dir" \
  -e APT_PACKAGES="$apt_packages" -e INPUTS="$inputs" -e TIMED="${TIMED:-}" \
  "$image" bash -euo pipefail -c '
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update
  # shellcheck disable=SC2086 # a space-separated package list
  apt-get -qq install -y --no-install-recommends rsync $APT_PACKAGES >/dev/null
  mkdir -p /work
  # Container root is the runner with rootless Docker. Elsewhere, return
  # newly built files to the owner of the bind mount even on a test failure.
  owner="$(stat -c %u:%g /work)"
  return_build() {
    if [ "$owner" != 0:0 ]; then chown -R "$owner" /work; fi
  }
  trap return_build EXIT
  cd /repo
  # By content (-c) and without the checkout'"'"'s times, which are all new.
  # shellcheck disable=SC2086 # a space-separated list of paths
  rsync -rlpcR --delete --delete-missing-args --exclude=.build --exclude=.git $INPUTS /work/
  cd "/work/$PACKAGE_DIR"
  swift --version
  # The tests spend most of their time in the database library, which a debug
  # build compiles without optimizing. Build a copy of it that is optimized;
  # our own code stays a debug build. The copy is made again when a pin
  # changes: SwiftPM goes by the copy, whatever the pin says.
  copy="$PWD/.build/optimized/GRDB.swift"
  pins="$(sha256sum Package.resolved)"
  if [ "$(cat "$copy.pins" 2>/dev/null || true)" != "$pins" ]; then
    if [ -d "$copy" ]; then swift package unedit --force GRDB.swift; fi
    swift package resolve
    rm -rf "${copy:?}" "${copy:?}.pins"
    mkdir -p "$copy"
    tar -C .build/checkouts/GRDB.swift --exclude=.git --exclude=./SQLiteCustom/src -c . | tar -C "$copy" -x
    cat >> "$copy/Package.swift" <<"SWIFT"

for target in package.targets where target.type == .regular {
    target.swiftSettings = (target.swiftSettings ?? []) + [.unsafeFlags(["-O"])]
}
SWIFT
    swift package edit GRDB.swift --path "$copy"
    printf "%s\n" "$pins" > "$copy.pins"
  fi
  # Each CI job shares the machine and has two cores to build and test on.
  jobs="${BUILD_JOBS:-$(nproc)}"
  # Without debug information, which only a debugger or the line numbers of a
  # crash need: the build is an eighth shorter.
  swift build --jobs "$jobs" --build-tests --disable-index-store -Xswiftc -gnone
  # The system'"'"'s SQLite counts every allocation under one lock for the whole
  # process, so tests with databases of their own wait for each other. Nothing
  # reads the count: switch it off (9 is SQLITE_CONFIG_MEMSTATUS) as the tests
  # load, before the first database opens.
  printf "%s\n" "int sqlite3_config(int, ...);" \
    "__attribute__((constructor)) static void uncounted(void) { sqlite3_config(9, 0); }" |
    clang -x c - -shared -fPIC -o .build/sqlite-uncounted.so -lsqlite3
  export LD_PRELOAD="$PWD/.build/sqlite-uncounted.so"
  if [ -z "$TIMED" ]; then
    # Keep wall-clock deadline and performance assertions independent of
    # unrelated test load on the hosted runner. Tests retain their own tasks.
    swift test --skip-build --no-parallel
  else
    # One test to a core: more only share the same time, and the deadlines
    # most tests hold something to would pass while they wait for a turn.
    swift test --skip-build --parallel --experimental-maximum-parallelization-width "$jobs" --skip "$TIMED"
    swift test --skip-build --no-parallel --filter "$TIMED"
  fi'
