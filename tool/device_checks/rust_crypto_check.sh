#!/usr/bin/env bash
# Device check for fhirant PR #136 (Argon2id and AES-256-GCM moved from
# pointycastle to fhirant_crypto, Rust). Run against the phone's server
# through `adb forward tcp:18080 tcp:8080`, Secure mode, account devcheck.
#
#   rust_crypto_check.sh before <dir>   on the build before #136
#   rust_crypto_check.sh after  <dir>   on a61ec43, installed over it
#
# before: signs in; writes Patients devcheck-b1..b3; takes a $backup in the
#   Bundle envelope (AES-GCM, pointycastle on the phone); runs a
#   Patient/$export and downloads its files (written AES-GCM framed by
#   pointycastle, decrypted by it on download). Keeps the job's manifest.
# after: signs in with the password pointycastle hashed; downloads the same
#   export files again (now decrypted by Rust) and compares them byte for
#   byte; deletes the Patients and restores the "before" envelope; refuses
#   a wrong passphrase; takes a new envelope and restores it; runs a new
#   export; changes the password (a hash Rust makes) and signs in with it,
#   then changes it back.
#
# Every step appends one line to <dir>/steps.tsv (step, expected, got,
# verdict) and flushes; response bodies go to <dir>/<step>.*.
set -u
phase=$1; dir=$2
B=https://127.0.0.1:18080
USER=devcheck; PASS='devcheck-pass-2026-12-04'; PASS2='devcheck-pass-2026-12-04-new'
PHRASE='device check backup phrase 2026-12-04'
mkdir -p "$dir"
log="$dir/steps.tsv"
[ -f "$log" ] || printf 'phase\tstep\texpected\tgot\tverdict\n' > "$log"
c() { curl -sk -m 120 "$@"; }
check() { # step expected got
  local v=FAIL; [ "$2" = "$3" ] && v=PASS
  printf '%s\t%s\t%s\t%s\t%s\n' "$phase" "$1" "$2" "$3" "$v" >> "$log"
  echo "$phase $1 expected=$2 got=$3 $v"
}
login() { # step password expected_status
  local code
  code=$(c -o "$dir/$1.json" -w '%{http_code}' -H 'content-type: application/json' \
    -d "{\"username\":\"$USER\",\"password\":\"$2\"}" $B/auth/login)
  check "$1" "$3" "$code"
}
# The server names itself by its own address; reach it through the forward.
local_url() { echo "$1" | sed -E "s#^https://[^/]+#$B#"; }
token() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["token"])' "$1"; }
put_patients() {
  for i in 1 2 3; do
    code=$(c -o "$dir/put_b$i.json" -w '%{http_code}' -X PUT -H "authorization: Bearer $T" \
      -H 'content-type: application/fhir+json' \
      -d "{\"resourceType\":\"Patient\",\"id\":\"devcheck-b$i\",\"name\":[{\"family\":\"Okello\",\"given\":[\"Akena$i\"]}]}" \
      $B/Patient/devcheck-b$i)
    check "put_patient_b$i" "200|201" "$( [ "$code" = 200 ] || [ "$code" = 201 ] && echo '200|201' || echo "$code")"
  done
}
count_patients() { # step expected
  local n
  n=0
  for i in 1 2 3; do
    [ "$(c -o /dev/null -w '%{http_code}' -H "authorization: Bearer $T" $B/Patient/devcheck-b$i)" = 200 ] && n=$((n+1))
  done
  check "$1" "$2" "$n"
}
delete_patients() {
  for i in 1 2 3; do
    c -o /dev/null -X DELETE -H "authorization: Bearer $T" $B/Patient/devcheck-b$i
  done
}
backup() { # step
  local code
  code=$(c -o "$dir/$1.envelope.json" -w '%{http_code}' -X POST -H "authorization: Bearer $T" \
    -H 'content-type: application/fhir+json' \
    -d "{\"resourceType\":\"Parameters\",\"parameter\":[{\"name\":\"passphrase\",\"valueString\":\"$PHRASE\"},{\"name\":\"format\",\"valueString\":\"bundle\"}]}" \
    $B/\$backup)
  check "$1" 200 "$code"
  check "$1_is_envelope" 1 "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("fhirantBackup"))' "$dir/$1.envelope.json")"
}
restore() { # step file passphrase expected_status
  local code
  code=$(c -o "$dir/$1.json" -w '%{http_code}' -X POST -H "authorization: Bearer $T" \
    -H "x-backup-passphrase: $3" -H 'content-type: application/json' \
    --data-binary "@$2" $B/\$restore)
  check "$1" "$4" "$code"
}
export_run() { # step  -> downloads files into $dir/<step>/
  local hdr loc code i
  hdr="$dir/$1.kickoff.headers"
  code=$(c -D "$hdr" -o "$dir/$1.kickoff.json" -w '%{http_code}' -H "authorization: Bearer $T" \
    -H 'accept: application/fhir+json' -H 'prefer: respond-async' "$B/Patient/\$export?_type=Patient")
  check "$1_kickoff" 202 "$code"
  loc=$(grep -i '^content-location:' "$hdr" | tr -d '\r' | cut -d' ' -f2)
  loc=$(local_url "$loc")
  echo "$loc" > "$dir/$1.status_url"
  for i in $(seq 60); do
    code=$(c -o "$dir/$1.manifest.json" -w '%{http_code}' -H "authorization: Bearer $T" "$loc")
    [ "$code" = 200 ] && break
    sleep 2
  done
  check "$1_complete" 200 "$code"
  download "$1" "$dir/$1.manifest.json"
}
download() { # step manifest -> $dir/<step>/<n>.ndjson
  local url n=0 code
  mkdir -p "$dir/$1"
  for url in $(python3 -c 'import json,sys;[print(o["url"]) for o in json.load(open(sys.argv[1]))["output"]]' "$2"); do
    url=$(local_url "$url")
    code=$(c -o "$dir/$1/$n.ndjson" -w '%{http_code}' -H "authorization: Bearer $T" "$url")
    check "$1_file$n" 200 "$code"
    n=$((n+1))
  done
  check "$1_files" ">0" "$( [ $n -gt 0 ] && echo '>0' || echo 0)"
}

check health 200 "$(c -o "$dir/$phase.health.json" -w '%{http_code}' $B/health)"
if [ "$phase" = before ]; then
  login login_admin "$PASS" 200; T=$(token "$dir/login_admin.json")
  login login_wrong_password "$PASS!" 401
  put_patients
  count_patients patients_present 3
  backup backup_before
  export_run export_before
elif [ "$phase" = after ]; then
  B4=$3  # the "before" directory
  login login_old_hash "$PASS" 200; T=$(token "$dir/login_old_hash.json")
  login login_wrong_password "$PASS!" 401
  # Files pointycastle wrote, decrypted now by Rust.
  download export_before_again "$B4/export_before.manifest.json"
  for f in "$B4"/export_before/*.ndjson; do
    cmp -s "$f" "$dir/export_before_again/$(basename "$f")"
    check "export_before_same_bytes_$(basename "$f")" 0 $?
  done
  count_patients patients_present 3
  delete_patients
  count_patients patients_deleted 0
  restore restore_wrong_passphrase "$B4/backup_before.envelope.json" "$PHRASE." 400
  count_patients patients_after_refused_restore 0
  restore restore_before_envelope "$B4/backup_before.envelope.json" "$PHRASE" 200
  count_patients patients_after_restore 3
  backup backup_after
  delete_patients
  restore restore_after_envelope "$dir/backup_after.envelope.json" "$PHRASE" 200
  count_patients patients_after_second_restore 3
  export_run export_after
  check export_after_has_b1 yes "$(grep -q devcheck-b1 "$dir"/export_after/*.ndjson && echo yes || echo no)"
  code=$(c -o "$dir/password_change.json" -w '%{http_code}' -X POST -H "authorization: Bearer $T" \
    -H 'content-type: application/json' \
    -d "{\"current_password\":\"$PASS\",\"new_password\":\"$PASS2\"}" $B/auth/password)
  check password_change 200 "$code"
  login login_new_hash "$PASS2" 200; T=$(token "$dir/login_new_hash.json")
  login login_old_password_after_change "$PASS" 401
  code=$(c -o "$dir/password_change_back.json" -w '%{http_code}' -X POST -H "authorization: Bearer $T" \
    -H 'content-type: application/json' \
    -d "{\"current_password\":\"$PASS2\",\"new_password\":\"$PASS\"}" $B/auth/password)
  check password_change_back 200 "$code"
fi
echo "FAILS: $(awk -F'\t' -v p="$phase" '$1==p && $5=="FAIL"' "$log" | wc -l)"
