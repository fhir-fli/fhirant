#!/usr/bin/env bash
# One GET /health per second through `adb forward tcp:18080 tcp:8080`, so the
# phone's address and Wi-Fi do not matter. One TSV line per poll, written as
# it happens: time (ms), http code, uptime. Used to time a stop and a start
# of the server (handover measurement, 2026-11-29).
#
#   poll_fast.sh <out.tsv> <seconds>
set -u
out=$1; seconds=$2
printf 'epoch_ms\thttp\tuptime\n' > "$out"
end=$(( $(date +%s) + seconds ))
while [ "$(date +%s)" -lt "$end" ]; do
  t=$(date +%s%3N)
  body=$(curl -sk -m 1 -w '\n%{http_code}' https://127.0.0.1:18080/health 2>/dev/null)
  code=$(printf '%s' "$body" | tail -n1)
  up=$(printf '%s' "$body" | head -n -1 | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("uptime",""))
except Exception: print("")')
  printf '%s\t%s\t%s\n' "$t" "$code" "$up" >> "$out"
  sleep 0.5
done
