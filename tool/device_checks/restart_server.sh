#!/usr/bin/env bash
# Force-stops the app, reopens it and starts its server; waits up to 30 s
# for /health through the adb forward. For device checks only.
SERIAL=3C15B1003EJ00000  # the OnePlus; another phone may be plugged in
here=$(cd "$(dirname "$0")" && pwd)
adb -s "$SERIAL" shell am force-stop dev.fhirfli.fhirant.app
sleep 2
adb -s "$SERIAL" shell am start -n dev.fhirfli.fhirant.app/dev.fhirfli.fhirant.MainActivity >/dev/null
sleep 6
python3 "$here/ui.py" tap Start >/dev/null
for i in $(seq 30); do
  sleep 1
  [ "$(curl -sk -m 2 -o /dev/null -w '%{http_code}' https://127.0.0.1:18080/health)" = 200 ] && { python3 "$here/ui.py" tap Close >/dev/null 2>&1; echo "up after ${i}s"; exit 0; }
done
echo "not up"; exit 1
