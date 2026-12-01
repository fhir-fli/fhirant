#!/usr/bin/env bash
# Does opening the app adopt a server the foreground service is running?
# Same procedure as tool/background_survival/RESULTS.md "Handover after a
# restart" (2026-11-29): poll GET /health every ~0.6 s through
# `adb forward tcp:18080 tcp:8080`, end the process with `am crash` at +5 s
# (Android restarts the service, which serves again), wait until the server
# answers again (Android delays the restart of a service that crashed
# recently: 2026-12-01 trial adopt2, nothing answered for 20 s), then 5 s
# more, open the app, and poll 30 s after. Adopted: the uptime keeps counting
# through the open. Taken over: it goes back to 0. If nothing answers within
# 120 s the trial is void and the app is not opened.
#
# Space trials: after crashes a minute apart, Android stopped restarting the
# service (2026-12-01 void-adopt3/4: nothing for 120 s; dumpsys showed
# crashCount=3, next restart in 55 min). <settle_s> (default 0) is how long
# the app serves before the crash.
#
#   adopt_trial.sh <out_dir> <label> [<settle_s>]
set -u
out=$1; label=$2; settle=${3:-0}
S=3C15B1003EJ00000; PKG=dev.fhirfli.fhirant.app
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
adb -s $S shell am start -n $PKG/dev.fhirfli.fhirant.MainActivity >/dev/null
sleep "$settle"
adb -s $S shell dumpsys activity services $PKG | grep -E 'restartCount|crashCount' > "$out/$label.service_before.txt"
adb -s $S forward tcp:18080 tcp:8080 >/dev/null
ev="$out/$label.events.tsv"
printf 'epoch_ms\tevent\n' > "$ev"
"$here/../background_survival/poll_fast.sh" "$out/$label.polls.tsv" 180 &
poller=$!
sleep 5
printf '%s\tam crash\n' "$(date +%s%3N)" >> "$ev"
adb -s $S shell am crash $PKG
sleep 2
deadline=$(( $(date +%s) + 120 ))
until curl -sk -m 1 -o /dev/null -w '%{http_code}' https://127.0.0.1:18080/health | grep -q 200; do
  if [ "$(date +%s)" -gt "$deadline" ]; then
    printf '%s\tvoid: nothing answered within 120 s\n' "$(date +%s%3N)" >> "$ev"
    kill $poller; echo "void $label"; exit 1
  fi
  sleep 0.5
done
printf '%s\tservice answering\n' "$(date +%s%3N)" >> "$ev"
sleep 5
printf '%s\tapp opened\n' "$(date +%s%3N)" >> "$ev"
adb -s $S shell am start -n $PKG/dev.fhirfli.fhirant.MainActivity >/dev/null
sleep 30
kill $poller
adb -s $S shell "ss -ltn 2>/dev/null | grep -c ':8080 '" > "$out/$label.listeners.txt"
echo "done $label"
