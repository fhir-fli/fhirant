#!/usr/bin/env bash
# Phone timing of the jobs PR #136 moved to Rust, A/B between a build
# before it (863d7f8, pointycastle) and after it (a61ec43). The same
# store is used by both: the app is reinstalled over itself with -r -d.
# The server must be running in Secure mode, account devcheck, reached
# through `adb forward tcp:18080 tcp:8080`.
#
#   rust_crypto_speed.sh load   <dir>          2,000 Patients of ~4 KB
#   rust_crypto_speed.sh run    <dir> <label>  time one build
#   rust_crypto_speed.sh unload <dir>          delete them
#
# run: GET /health x20 (the cost of a request with no crypto: the
# instrument's floor); POST /auth/login x8 (Argon2id verify);
# $backup as a Bundle envelope x5 (PBKDF2 210,000, unchanged, then
# AES-GCM over the Bundle); Patient/$export x3 (kick-off to complete:
# writes AES-GCM frames) and the download of its files (decrypts them).
# Times are curl's time_total in seconds; one line per request appended
# to <dir>/times.tsv and flushed.
#
# The password comes from DEVCHECK_PASSWORD.
set -u
cmd=$1; dir=$2; label=${3:-}
B=https://127.0.0.1:18080
: "${DEVCHECK_PASSWORD:?set DEVCHECK_PASSWORD}"
PHRASE='device check backup phrase 2026-12-04'
mkdir -p "$dir"
out="$dir/times.tsv"
[ -f "$out" ] || printf 'label\tjob\trun\tstatus\tseconds\tbytes\n' > "$out"
c() { curl -sk -m 300 "$@"; }
login_body="{\"username\":\"devcheck\",\"password\":\"$DEVCHECK_PASSWORD\"}"
token() {
  c -H 'content-type: application/json' -d "$login_body" $B/auth/login |
    python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])'
}
rec() { # job run "status seconds bytes"
  printf '%s\t%s\t%s\t%s\n' "$label" "$1" "$2" "$(echo "$3" | tr ' ' '\t')" >> "$out"
  echo "$label $1 $2 $3"
}
local_url() { echo "$1" | sed -E "s#^https://[^/]+#$B#"; }

case $cmd in
load)
  T=$(token)
  pad=$(python3 -c 'print("x"*4000)')
  for batch in $(seq 0 9); do
    python3 - "$batch" "$pad" > "$dir/load_$batch.json" <<'EOF'
import json, sys
b, pad = int(sys.argv[1]), sys.argv[2]
entries = []
for i in range(b * 200, b * 200 + 200):
    pid = f"speed-{i:04d}"
    entries.append({
        "fullUrl": f"Patient/{pid}",
        "resource": {"resourceType": "Patient", "id": pid,
                     "name": [{"family": "Okello", "given": [f"S{i}"]}],
                     "extension": [{"url": "http://example.org/pad",
                                    "valueString": pad}]},
        "request": {"method": "PUT", "url": f"Patient/{pid}"}})
print(json.dumps({"resourceType": "Bundle", "type": "transaction",
                  "entry": entries}))
EOF
    code=$(c -o "$dir/load_$batch.response.json" -w '%{http_code}' -H "authorization: Bearer $T" \
      -H 'content-type: application/fhir+json' --data-binary "@$dir/load_$batch.json" $B/)
    rm "$dir/load_$batch.json"
    echo "load batch $batch: $code"
  done
  ;;
unload)
  # Paced: a plain loop of 2,000 DELETEs ran into the 600-a-minute limit
  # and most were refused with 429 (2026-12-04).
  python3 "$(dirname "$0")/delete_test_patients.py" "$dir/deletes.tsv" "$DEVCHECK_PASSWORD"
  ;;
run)
  for i in $(seq 20); do
    rec health "$i" "$(c -o /dev/null -w '%{http_code} %{time_total} %{size_download}' $B/health)"
  done
  # The credential routes allow 10 requests a minute per address
  # (authMaxRequests): 8 timed sign-ins, and the last one's token serves
  # the rest of the run.
  for i in $(seq 8); do
    rec login "$i" "$(c -o "$dir/login.json" -w '%{http_code} %{time_total} %{size_download}' \
      -H 'content-type: application/json' -d "$login_body" $B/auth/login)"
  done
  T=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["token"])' "$dir/login.json")
  rm -f "$dir/login.json"
  for i in $(seq 5); do
    rec backup_envelope "$i" "$(c -o "$dir/$label.backup.json" -w '%{http_code} %{time_total} %{size_download}' \
      -X POST -H "authorization: Bearer $T" -H 'content-type: application/fhir+json' \
      -d "{\"resourceType\":\"Parameters\",\"parameter\":[{\"name\":\"passphrase\",\"valueString\":\"$PHRASE\"},{\"name\":\"format\",\"valueString\":\"bundle\"}]}" \
      $B/\$backup)"
  done
  rm -f "$dir/$label.backup.json"
  for i in $(seq 3); do
    hdr="$dir/$label.export$i.headers"
    start=$(date +%s.%N)
    c -D "$hdr" -o /dev/null -H "authorization: Bearer $T" -H 'accept: application/fhir+json' \
      -H 'prefer: respond-async' "$B/Patient/\$export?_type=Patient"
    loc=$(local_url "$(grep -i '^content-location:' "$hdr" | tr -d '\r' | cut -d' ' -f2)")
    code=000
    for _ in $(seq 600); do
      code=$(c -o "$dir/$label.manifest.json" -w '%{http_code}' -H "authorization: Bearer $T" "$loc")
      [ "$code" = 200 ] && break
      sleep 0.2
    done
    rec export_write "$i" "$code $(python3 -c "import time;print(round(time.time()-$start,3))") 0"
    n=0
    for url in $(python3 -c 'import json,sys;[print(o["url"]) for o in json.load(open(sys.argv[1]))["output"]]' "$dir/$label.manifest.json"); do
      rec "export_read_file$n" "$i" "$(c -o /dev/null -w '%{http_code} %{time_total} %{size_download}' \
        -H "authorization: Bearer $T" "$(local_url "$url")")"
      n=$((n+1))
    done
    c -o /dev/null -X DELETE -H "authorization: Bearer $T" "$loc"
    rm -f "$dir/$label.manifest.json" "$hdr"
  done
  ;;
esac
