#!/usr/bin/env bash
# Waits until nothing else uses the OnePlus: no other laptop process names
# its serial, and no screen_runner (or other non-Android binary under
# /data/local/tmp) runs on it, on 3 checks in a row a minute apart.
# Logs every check to $1 and flushes; exits 0 when free, 1 after $2 hours.
SERIAL=3C15B1003EJ00000; log=$1; hours=${2:-10}; me=$$; quiet=0
end=$(( $(date +%s) + hours*3600 ))
while [ "$(date +%s)" -lt "$end" ]; do
  laptop=$(ps -eo pid,args | grep "$SERIAL" | grep -v grep | grep -v "wait_phone_free" | awk -v me=$me '$1!=me' | wc -l)
  phone=$(adb -s $SERIAL shell "ps -A -o ARGS" 2>/dev/null | grep -c "/data/local/tmp\|screen_runner")
  state=$(adb -s $SERIAL get-state 2>/dev/null)
  if [ "$state" = device ] && [ "$laptop" = 0 ] && [ "$phone" = 0 ]; then quiet=$((quiet+1)); else quiet=0; fi
  echo "$(date +%T) state=$state laptop_users=$laptop phone_jobs=$phone quiet=$quiet" >> "$log"
  [ $quiet -ge 3 ] && { echo FREE >> "$log"; exit 0; }
  sleep 60
done
echo TIMEOUT >> "$log"; exit 1
