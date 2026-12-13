#!/bin/bash
# Checks every committed pubspec.lock against the OSV vulnerability database
# (https://osv.dev) and fails if any locked package version has a published
# advisory. CI runs it on every push and pull request (.github/workflows/ci.yml,
# job `osv`).
#
# Only the two apps commit a lock file (packages/fhirant and
# packages/fhirant_server; the libraries do not, per .gitignore). Those two
# are what ships: the phone app and the server image are both built from
# them, and the libraries' dependencies are resolved inside them. The list
# comes from `git ls-files`, so a lock file committed later is checked too.
#
# Not covered: the busybox binary and the Dart runtime in the server image.
# OSV-Scanner 2.7.1 finds no package in busybox:musl ("No package sources
# found", tried 2026-12-12), so an image scan would check nothing.
#
# Before the real check, the script proves the scanner can find a known
# advisory: a copy of a lock file with jose 0.3.2 added must be flagged
# GHSA-vm9r-h74p-hg97. If that self-test does not fail, nothing is trusted.
#
# Usage: tool/osv_check.sh [output dir]   (default .dart_tool/osv)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$ROOT/.dart_tool/osv}
mkdir -p "$OUT"
cd "$ROOT" || exit 2

VERSION=2.7.1
SHA256=fb7dab19a8bd9bbe5c3189f09d4b7ee1820c9553a23bac202648a56efd2f6ee8
BIN=$OUT/osv-scanner-$VERSION

if ! echo "$SHA256  $BIN" | sha256sum -c --status 2>/dev/null; then
  curl -sSfL -o "$BIN.part" \
    "https://github.com/google/osv-scanner/releases/download/v$VERSION/osv-scanner_linux_amd64" ||
    { echo "FAIL: could not download OSV-Scanner $VERSION"; exit 2; }
  if ! echo "$SHA256  $BIN.part" | sha256sum -c --status; then
    echo "FAIL: OSV-Scanner download does not match its pinned SHA-256"
    exit 2
  fi
  mv "$BIN.part" "$BIN"
  chmod +x "$BIN"
fi

mapfile -t LOCKS < <(git ls-files '*pubspec.lock')
if [ "${#LOCKS[@]}" -eq 0 ]; then
  echo "FAIL: no committed pubspec.lock found"
  exit 2
fi

# Self-test: the scanner must flag a version with a known advisory. The copy
# must be named pubspec.lock: OSV-Scanner picks its reader by file name.
mkdir -p "$OUT/selftest"
python3 - "${LOCKS[0]}" "$OUT/selftest/pubspec.lock" <<'EOF'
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
open(sys.argv[2], 'w').write(s.replace('packages:\n', 'packages:\n' + entry, 1))
EOF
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
case $status in
  0) echo "PASS: ${#LOCKS[@]} lock files, no advisories" ;;
  1) echo "FAIL: advisories found in the lock files above" ;;
  *) echo "FAIL: OSV-Scanner exited $status" ;;
esac
exit $status
