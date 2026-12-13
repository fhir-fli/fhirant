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
# Before the real check it proves the scanner finds a known advisory in each
# kind of lock file it reads (pub.dev, crates.io, Maven); see the self-test.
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

# Self-test: for each kind of lock file read here, the scanner must flag a
# version with a known advisory. Each probe is a copy of a real lock with
# one version made old (or, for Gradle, one line), named as the scanner
# expects: it picks its reader by file name.
#   pub.dev    jose 0.3.2        GHSA-vm9r-h74p-hg97
#   crates.io  ring 0.17.11      RUSTSEC-2025-0009
#   Maven      okio 3.3.0        GHSA-w33c-445m-f8w7
rm -rf "$OUT/selftest"
mkdir -p "$OUT/selftest/pub" "$OUT/selftest/cargo" "$OUT/selftest/maven"
if ! python3 - "$OUT/selftest" <<'EOF'
import re
import sys
out = sys.argv[1]
s = open('packages/fhirant_server/pubspec.lock').read()
assert 'packages:\n' in s and '\n  jose:\n' not in s
entry = (
    '  jose:\n    dependency: transitive\n    description:\n'
    '      name: jose\n      sha256: "' + '0' * 64 + '"\n'
    '      url: "https://pub.dev"\n    source: hosted\n'
    '    version: "0.3.2"\n')
open(out + '/pub/pubspec.lock', 'w').write(
    s.replace('packages:\n', 'packages:\n' + entry, 1))
c = open('packages/fhirant_crypto/rust/Cargo.lock').read()
c, n = re.subn(r'(name = "ring"\nversion = )"[^"]+"', r'\1"0.17.11"', c)
assert n == 1, 'ring is not locked once in Cargo.lock'
open(out + '/cargo/Cargo.lock', 'w').write(c)
open(out + '/maven/gradle.lockfile', 'w').write(
    'com.squareup.okio:okio:3.3.0=releaseRuntimeClasspath\nempty=\n')
EOF
then
  echo "FAIL: could not build the self-test lock files"
  exit 2
fi
for probe in "pub/pubspec.lock GHSA-vm9r-h74p-hg97" \
             "cargo/Cargo.lock RUSTSEC-2025-0009" \
             "maven/gradle.lockfile GHSA-w33c-445m-f8w7"; do
  set -- $probe
  "$BIN" scan source -L "$OUT/selftest/$1" > "$OUT/selftest/$2.txt" 2>&1
  code=$?
  if [ "$code" -ne 1 ] || ! grep -q "$2" "$OUT/selftest/$2.txt"; then
    echo "FAIL: self-test: $1 was not flagged $2 (exit $code); see $OUT/selftest/$2.txt"
    exit 2
  fi
  echo "self-test: $1 flagged $2"
done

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
