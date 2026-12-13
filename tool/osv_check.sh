#!/bin/bash
# Checks the dependency versions fhirant ships against the OSV vulnerability
# database (https://osv.dev) and fails if any has a published advisory. CI
# runs it on every push, pull request and the weekly run
# (.github/workflows/ci.yml, job `osv`).
#
# What it reads:
# - every committed pubspec.lock and Cargo.lock under packages/: the phone
#   app (packages/fhirant), the server (packages/fhirant_server) and the
#   Rust crypto library (packages/fhirant_crypto/rust), which is built into
#   the app and copied into the server image. The Dart libraries commit no
#   lock (see .gitignore); their dependencies are resolved inside the app's
#   and the server's. Lock files under tool/ belong to trials that ship
#   nothing.
# - any further lock files named as arguments. CI passes the Android
#   release libraries written by tool/android_release_lock.sh.
#
# Not covered here:
# - the server image's Debian packages (libc6, ca-certificates, libgcc-s1):
#   tool/osv_image_check.sh, in the `docker` job. busybox in the image has
#   no package record and is checked by neither.
# - the SQLite3 Multiple Ciphers source the sqlite3 package's build hook
#   compiles; OSV has no record type for it.
# - iOS: the app is not built for iOS, and no Podfile exists.
#
# Before the real check it proves the scanner finds a known advisory: a copy
# of a lock file with jose 0.3.2 added must be flagged GHSA-vm9r-h74p-hg97.
# Every lock file must also yield at least one package; a lock the scanner
# reads as empty would otherwise pass.
#
# Usage: tool/osv_check.sh [extra lock file ...]
# Output: .dart_tool/osv (OSV_OUT overrides).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OSV_OUT:-$ROOT/.dart_tool/osv}
mkdir -p "$OUT"
EXTRA=()
for f in "$@"; do EXTRA+=("$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"); done
cd "$ROOT" || exit 2

. "$ROOT/tool/osv_scanner.sh"
BIN=$(osv_scanner_bin "$OUT") || exit 2

mapfile -t LOCKS < <(git ls-files 'packages/**pubspec.lock' 'packages/**Cargo.lock')
LOCKS+=("${EXTRA[@]}")
if [ "${#LOCKS[@]}" -eq 0 ]; then
  echo "FAIL: no lock file found"
  exit 2
fi

# Self-test: the scanner must flag a version with a known advisory. The copy
# must be named pubspec.lock: OSV-Scanner picks its reader by file name.
rm -rf "$OUT/selftest"
mkdir -p "$OUT/selftest"
if ! python3 - packages/fhirant_server/pubspec.lock "$OUT/selftest/pubspec.lock" <<'EOF'
import sys
s = open(sys.argv[1]).read()
entry = '''  jose:
    dependency: transitive
    description:
      name: jose
      sha256: "0000000000000000000000000000000000000000000000000000000000000000"
      url: "https://pub.dev"
    source: hosted
    version: "0.3.2"
'''
assert 'packages:\n' in s, 'no packages: section in ' + sys.argv[1]
assert '\n  jose:\n' not in s, 'jose is already locked in ' + sys.argv[1]
open(sys.argv[2], 'w').write(s.replace('packages:\n', 'packages:\n' + entry, 1))
EOF
then
  echo "FAIL: could not build the self-test lock file"
  exit 2
fi
"$BIN" scan source -L "$OUT/selftest/pubspec.lock" > "$OUT/selftest.txt" 2>&1
selftest=$?
if [ "$selftest" -ne 1 ] || ! grep -q GHSA-vm9r-h74p-hg97 "$OUT/selftest.txt"; then
  echo "FAIL: self-test: jose 0.3.2 was not flagged (exit $selftest); see $OUT/selftest.txt"
  exit 2
fi
echo "self-test: jose 0.3.2 flagged GHSA-vm9r-h74p-hg97"

args=()
for f in "${LOCKS[@]}"; do args+=(-L "$f"); done
"$BIN" scan source "${args[@]}" > "$OUT/scan.txt" 2>&1
status=$?
cat "$OUT/scan.txt"

# Each lock file must have been read and must have held packages.
empty=0
for f in "${LOCKS[@]}"; do
  n=$(grep -F "$f file and found " "$OUT/scan.txt" | sed -E 's/.* found ([0-9]+) packages.*/\1/' | head -1)
  if [ -z "$n" ] || [ "$n" -eq 0 ]; then
    echo "FAIL: no packages read from $f"
    empty=1
  else
    echo "read $n packages from $f"
  fi
done
[ "$empty" -eq 0 ] || exit 2

case $status in
  0) echo "PASS: ${#LOCKS[@]} lock files, no advisories" ;;
  1) echo "FAIL: advisories found in the lock files above" ;;
  *) echo "FAIL: OSV-Scanner exited $status" ;;
esac
exit $status
