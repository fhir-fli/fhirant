#!/bin/bash
# Checks the AuditEvents fhirant writes and forwards with HL7's own
# validator (validator_cli, FHIR 4.3.0), as fhir_validation checks them in
# the server. The relay test writes every AuditEvent the cloud server holds
# after a phone -> ground -> cloud relay to $DUMP, one file each; the
# validator's report goes to $OUT/hl7.txt.
# Usage: run.sh [jar]   (default ~/.fhir/validator_cli.jar)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=$(cd "$HERE/../.." && pwd)
JAR=${1:-$HOME/.fhir/validator_cli.jar}
OUT=$HERE/out
DUMP=$OUT/events
rm -rf "$OUT"; mkdir -p "$DUMP"
cd "$PKG" || exit 1
FHIRANT_AUDIT_DUMP=$DUMP timeout 900 dart test test/integration/audit_relay_test.dart \
  -N "reach the cloud server through the ground" > "$OUT/relay_test.txt" 2>&1
echo "relay test exit $?" > "$OUT/summary.txt"
echo "events $(ls "$DUMP" | wc -l)" >> "$OUT/summary.txt"
java -jar "$JAR" -version 4.3.0 -tx n/a "$DUMP" > "$OUT/hl7.txt" 2>&1
echo "validator exit $?" >> "$OUT/summary.txt"
grep -E "^(Success|\*FAILURE\*)|errors?, [0-9]+ warnings" "$OUT/hl7.txt" >> "$OUT/summary.txt"
cat "$OUT/summary.txt"
