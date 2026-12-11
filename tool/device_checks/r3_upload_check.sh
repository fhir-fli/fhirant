#!/usr/bin/env bash
# Device check for fhirant PR #166 (HIPAA R3): the ground server's records
# reach the cloud server on their own, with the phone's screen off.
#
# The cloud server is the CLI on this laptop over HTTPS with a self-signed
# certificate; the phone reaches it through `adb reverse` at
# https://127.0.0.1:18443. The phone's own server (the app, started from its
# Start button, in its foreground service) is reached through
# `adb forward tcp:18080 tcp:8080`. The app is in Secure mode with the
# administrator below (its admin routes refuse everything in Experimentation
# mode), created and signed in on the phone before setup.
#
#   r3_upload_check.sh setup <dir>    cloud up, phone registered there, the
#                                     cloud set as the phone's receiver
#   r3_upload_check.sh record <dir> <id> [idle]   (<id> new to the phone)
#                                     saves Patient <id> on the phone, turns
#                                     the screen off (and, with idle, forces
#                                     Doze), then asks the cloud for it every
#                                     15 s for up to 12 min
#   r3_upload_check.sh cleanup <dir>  deletes the test patients, stops the
#                                     cloud, removes the forwards
#
# Every step appends one line to <dir>/steps.tsv (step, expected, got,
# verdict) and flushes; bodies go to <dir>/<step>.*.
set -u
phase=$1; dir=$2
SERIAL=3C15B1003EJ00000  # the OnePlus; another phone may be plugged in
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
PHONE=https://127.0.0.1:18080
CLOUD=https://127.0.0.1:18443
ADMIN=cloudcheck; ADMIN_PASS='Cloudcheck-pass-2026-12-09'
PHONE_ADMIN=groundcheck; PHONE_PASS='Groundcheck-pass-2026-12-09'
mkdir -p "$dir"
log="$dir/steps.tsv"
[ -f "$log" ] || printf 'phase\tstep\texpected\tgot\tverdict\ttime\n' > "$log"
a() { adb -s "$SERIAL" "$@"; }
check() { # step expected got
  local v=FAIL; [ "$2" = "$3" ] && v=PASS
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" "$1" "$2" "$3" "$v" "$(date +%T)" >> "$log"
  echo "$phase $1 expected=$2 got=$3 $v"
}
p() { curl -sk -m 60 -H "authorization: Bearer $PT" "$@"; }  # the phone: its own certificate
c() { curl -s -m 60 --cacert "$dir/cloud/cert.pem" "$@"; }
cloud_token() {
  c -H 'content-type: application/json' \
    -d "{\"username\":\"$ADMIN\",\"password\":\"$ADMIN_PASS\"}" "$CLOUD/auth/login" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])'
}
phone_token() {
  curl -sk -m 60 -H 'content-type: application/json' \
    -d "{\"username\":\"$PHONE_ADMIN\",\"password\":\"$PHONE_PASS\"}" "$PHONE/auth/login" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])'
}
PT=

case "$phase" in
setup)
  mkdir -p "$dir/cloud/db"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$dir/cloud/key.pem" -out "$dir/cloud/cert.pem" -days 2 \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 2>"$dir/openssl.log"
  fp=$(openssl x509 -in "$dir/cloud/cert.pem" -noout -fingerprint -sha256 | cut -d= -f2)
  echo "$fp" > "$dir/cloud/fingerprint.txt"
  (cd "$repo/packages/fhirant_server" && \
    FHIRANT_ENCRYPTION_KEY=r3-device-check-key FHIRANT_ADMIN_USERNAME=$ADMIN \
    FHIRANT_ADMIN_PASSWORD=$ADMIN_PASS exec dart run bin/server.dart \
    --port 18443 --db-path "$dir/cloud/db" --https --base-url "$CLOUD" \
    --spec-path "$repo/packages/fhirant_server/assets/fhir_spec" \
    --cert-path "$dir/cloud/cert.pem" --key-path "$dir/cloud/key.pem") \
    > "$dir/cloud/server.log" 2>&1 &
  echo $! > "$dir/cloud/pid"
  up=no
  for i in $(seq 600); do  # the specification load takes a while
    sleep 1
    [ "$(c -o /dev/null -w '%{http_code}' $CLOUD/health)" = 200 ] && { up=yes; break; }
  done
  check cloud_up yes $up
  a reverse tcp:18443 tcp:18443 >/dev/null
  a forward tcp:18080 tcp:8080 >/dev/null
  check phone_health 200 "$(p -o /dev/null -w '%{http_code}' $PHONE/health)"
  PT=$(phone_token)
  p -o "$dir/registration.json" $PHONE/admin/audit-forwarding
  id=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["client_id"])' "$dir/registration.json")
  body=$(python3 -c '
import json,sys
r=json.load(open(sys.argv[1]))
print(json.dumps({"name":"Ground server (OnePlus)","jwks":r["jwks"],
  "system_scopes":r["system_scopes"],"device":True,"audit_forwarder":True}))' "$dir/registration.json")
  T=$(cloud_token)
  enc=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$id")
  code=$(c -o "$dir/register.json" -w '%{http_code}' -X PUT \
    -H "authorization: Bearer $T" -H 'content-type: application/json' \
    -d "$body" "$CLOUD/admin/clients/$enc")
  check register_at_cloud 201 "$code"
  code=$(p -o "$dir/receiver.json" -w '%{http_code}' -X PUT -H 'content-type: application/json' \
    -d "{\"receiver\":\"$CLOUD\",\"receiver_certificate\":\"$fp\"}" $PHONE/admin/audit-forwarding)
  check set_receiver 200 "$code"
  ;;
record)
  pid=$3; idle=${4:-}
  PT=$(phone_token)
  saved=$(date +%s)  # arrival is timed from the save
  code=$(p -o "$dir/put_$pid.json" -w '%{http_code}' -X PUT -H 'content-type: application/fhir+json' \
    -d "{\"resourceType\":\"Patient\",\"id\":\"$pid\",\"name\":[{\"family\":\"Okello\",\"given\":[\"Akena\"]}]}" \
    "$PHONE/Patient/$pid")
  check "put_$pid" 201 "$code"
  # Unplugged before the screen goes off: Android wakes the screen when the
  # power state changes (2026-12-10: unplugging after the sleep key woke it,
  # and it stayed on; runs/2026-12-10-r3/NOTES.md).
  [ "$idle" = idle ] && { a shell dumpsys battery unplug >/dev/null; sleep 3; }
  a shell input keyevent KEYCODE_SLEEP
  sleep 2
  check "screen_off_$pid" false "$(a shell dumpsys power | grep -o 'mWakefulness=[A-Za-z]*' | grep -q Awake && echo true || echo false)"
  if [ "$idle" = idle ]; then
    a shell dumpsys deviceidle force-idle > "$dir/idle_$pid.txt" 2>&1
    check "doze_$pid" IDLE "$(a shell dumpsys deviceidle get deep | tr -d '\r')"
  fi
  got=no
  T=$(cloud_token)
  for i in $(seq 48); do
    sleep 15
    code=$(c -o "$dir/cloud_$pid.json" -w '%{http_code}' -H "authorization: Bearer $T" "$CLOUD/Patient/$pid")
    awake=$(a shell dumpsys power | grep -o 'mWakefulness=[A-Za-z]*' | cut -d= -f2)
    idlestate=$(a shell dumpsys deviceidle get deep | tr -d '\r')
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%T)" "$pid" "$code" "$awake" "$idlestate" >> "$dir/polls.tsv"
    [ "$code" = 200 ] && { got=yes; break; }
  done
  check "at_cloud_$pid" yes "$got"
  echo "$pid arrived $(( $(date +%s) - saved )) s after it was saved (polled every 15 s)" | tee -a "$dir/arrivals.txt"
  if [ "$idle" = idle ]; then
    a shell dumpsys deviceidle unforce >/dev/null
    a shell dumpsys battery reset >/dev/null
  fi
  PT=$(phone_token)
  p -o "$dir/status_after_$pid.json" $PHONE/admin/audit-forwarding
  ;;
cleanup)
  T=$(cloud_token); PT=$(phone_token)
  # Whatever an idle run that died partway left faked.
  a shell dumpsys deviceidle unforce >/dev/null
  a shell dumpsys battery reset >/dev/null
  for pid in $(cut -f2 "$dir/polls.tsv" 2>/dev/null | sort -u); do
    check "delete_phone_$pid" 204 "$(p -o /dev/null -w '%{http_code}' -X DELETE $PHONE/Patient/$pid)"
  done
  p -o /dev/null -X PUT -H 'content-type: application/json' -d '{"receiver":null}' $PHONE/admin/audit-forwarding
  kill "$(cat "$dir/cloud/pid")" 2>/dev/null
  a reverse --remove tcp:18443 >/dev/null 2>&1
  a forward --remove tcp:18080 >/dev/null 2>&1
  rm -rf "$dir/cloud/db" "$dir/cloud/key.pem"
  check cleanup done done
  ;;
esac
