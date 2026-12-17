#!/bin/bash
# Checks fhirant's own extension definitions (assets/fhir_spec/
# fhirant-extensions.ndjson) with HL7's validator (validator_cli, FHIR
# 4.3.0): each definition itself, then Subscriptions that use them, loaded
# as an implementation guide (-ig). Cases: none, each, both (expected
# clean); the count twice, wrong by R4B defining-extensions.html (read
# 2026-12-16), "Maximum Cardinality": "If the Extension maximum cardinality
# is 1, then the extension is only allowed once on any element on which it
# appears."; a compartment naming an Observation, wrong by the definition's
# own value[x] type, Reference with targetProfile Patient (both recorded to
# see whether HL7's validator reports them); the count as text, the count
# on a Patient (expected errors). One report per file: out/hl7-<case>.txt;
# one line per file: out/summary.txt.
# Usage: run.sh [jar]   (default ~/.fhir/validator_cli.jar)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=$(cd "$HERE/../../.." && pwd)
JAR=${1:-$HOME/.fhir/validator_cli.jar}
OUT=$HERE/out
rm -rf "$OUT"; mkdir -p "$OUT/defs" "$OUT/cases"
python3 - "$PKG/assets/fhir_spec/fhirant-extensions.ndjson" "$OUT" <<'PY'
import json, sys
src, out = sys.argv[1], sys.argv[2]
urls = {}
for line in open(src, encoding='utf-8'):
    if line.strip():
        sd = json.loads(line)
        urls[sd['id']] = sd['url']
        open(f"{out}/defs/{sd['id']}.json", 'w').write(json.dumps(sd, indent=1))
fail = {'url': urls['fhirant-subscription-consecutive-failures'], 'valueInteger': 3}
comp = {'url': urls['fhirant-subscription-compartment'],
        'valueReference': {'reference': 'Patient/p1'}}
def sub(name, ext):
    r = {'resourceType': 'Subscription', 'id': name,
         'text': {'status': 'generated', 'div': '<div xmlns="http://www.w3.org/1999/xhtml">Potassium results</div>'},
         'status': 'active', 'reason': 'Tell the ward when a potassium result is saved',
         'criteria': 'Observation?code=http://loinc.org|2823-3',
         'channel': {'type': 'rest-hook', 'endpoint': 'https://ward-alerts.fhirfli.dev/hook'}}
    if ext: r['extension'] = ext
    return r
cases = {
    'clean-none': sub('none', []),
    'clean-failures': sub('failures', [fail]),
    'clean-compartment': sub('compartment', [comp]),
    'clean-both': sub('both', [fail, comp]),
    'wrong-failures-twice': sub('twice', [fail, fail]),
    'wrong-compartment-observation': sub('observation', [
        {'url': comp['url'], 'valueReference': {'reference': 'Observation/o1'}}]),
    'bad-failures-text': sub('text', [{'url': fail['url'], 'valueString': 'three'}]),
    'bad-failures-on-patient': {'resourceType': 'Patient', 'id': 'onpatient',
        'text': {'status': 'generated', 'div': '<div xmlns="http://www.w3.org/1999/xhtml">A patient</div>'},
        'extension': [fail]},
}
for k, v in cases.items():
    open(f"{out}/cases/{k}.json", 'w').write(json.dumps(v, indent=1))
PY
cd "$OUT" || exit 1
: > summary.txt
for f in defs/*.json; do
  java -jar "$JAR" -version 4.3.0 -tx n/a "$f" > "hl7-$(basename "$f" .json).txt" 2>&1
  echo "$f exit $? $(grep -E -o '[0-9]+ errors?, [0-9]+ warnings?' "hl7-$(basename "$f" .json).txt" | head -1)" >> summary.txt
done
for f in cases/*.json; do
  java -jar "$JAR" -version 4.3.0 -tx n/a -ig defs "$f" > "hl7-$(basename "$f" .json).txt" 2>&1
  echo "$f exit $? $(grep -E -o '[0-9]+ errors?, [0-9]+ warnings?' "hl7-$(basename "$f" .json).txt" | head -1)" >> summary.txt
done
cat summary.txt
