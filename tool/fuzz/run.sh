#!/bin/bash
# Fuzzes the server: packages/fhirant_server/test/fuzz/server_request_fuzz.dart
# under the coverage-guided `fuzz` tool (pub.dev package fuzz, libFuzzer
# driven over dart:ffi; needs clang with compiler-rt).
#
#   tool/fuzz/run.sh SECONDS [OUT]
#
# OUT (default packages/fhirant_server/.dart_tool/fuzz-run) gets:
#   corpus/       the starting inputs (make_server_corpus.dart) plus every
#                 input the run found that reached new code
#   run.log       the fuzzer's own log
#   stats.tsv     memory against store size (server_request_fuzz.dart)
#   crashes/      one minimized input per distinct failure, and
#   crashes_report.json
# Exit: 0 when the run ended with no failure. Anything else is a failure:
# 77 for crashes (crashes_report.json lists them); a run that ran out of
# memory exited 71 on 2026-12-12 (run.log says "ERROR: libFuzzer"). Read
# run.log for any other value.
#
# The fuzz tool must already be on the PATH (`fuzz`); see the `fuzz` job in
# .github/workflows/ci.yml for the version this repository uses.
# The body is one function, read whole before it runs: bash reads a script
# as it goes, and an edit to this file during a run once made a running
# copy execute a fragment of a line (2026-12-12).
main() {
set -u
SECONDS_BUDGET=${1:?usage: tool/fuzz/run.sh SECONDS [OUT]}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PKG=$ROOT/packages/fhirant_server
OUT=${2:-$PKG/.dart_tool/fuzz-run}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
cd "$PKG" || exit 2

# The server writes exports and backup temp files; keep them out of /tmp
# (a tmpfs with a quota on the development machine).
mkdir -p "$OUT/tmp"
export TMPDIR=$OUT/tmp
# One line per 5000 inputs: inputs, RSS MB, history rows, AuditEvents.
export FUZZ_STATS=$OUT/stats.tsv
rm -f "$FUZZ_STATS"

dart pub get > "$OUT/pub_get.log" 2>&1 || { echo "FAIL: dart pub get"; exit 2; }
# Builds the native libraries (SQLite3 Multiple Ciphers, fhirant_crypto)
# the way `dart test` does, before the fuzzer needs them.
mkdir -p "$OUT/corpus"
dart run test/fuzz/make_server_corpus.dart "$OUT/corpus" > "$OUT/corpus.log" 2>&1 ||
  { echo "FAIL: corpus; see $OUT/corpus.log"; cat "$OUT/corpus.log"; exit 2; }
tail -1 "$OUT/corpus.log"

# --timeout: $fhirpath stops a runaway expression at 10 s
# (program_sandbox.dart), so one input may take that long legitimately.
# --max-len: the largest starting input is about 6 kB.
# --rss-limit-mb: the instrumented server starts at about 1.8 GB (run.log,
# 2026-12-12), so the tool's default 2 GB ceiling stopped the first run.
fuzz run \
  --work-dir="$OUT/work" \
  --max-total-time="$SECONDS_BUDGET" \
  --runs=1000000000 \
  --timeout=15 \
  --max-len=8192 \
  --rss-limit-mb=4096 \
  --heap-limit-mb=3072 \
  test/fuzz/server_request_fuzz.dart "$OUT/corpus" > "$OUT/run.log" 2>&1
status=$?
rm -rf "$OUT/crashes"
mkdir -p "$OUT/crashes"
[ -d "$OUT/work/crashes" ] && cp -r "$OUT/work/crashes/." "$OUT/crashes/"
[ -f "$OUT/work/crashes_report.json" ] && cp "$OUT/work/crashes_report.json" "$OUT/"
grep -E '^#[0-9]+ +DONE|^Done [0-9]+ runs|^TOTAL' "$OUT/run.log"
sed -n '/DEDUPLICATED CRASH SUMMARY/,$p' "$OUT/run.log" | grep -E '^\[CRASH|Message:'
echo "exit $status"
exit $status
}
main "$@"
exit $?
