#!/usr/bin/env bash
# Runs packages/fhirant/integration_test/store_vault_test.dart on an Android
# device and answers its three screen-lock prompts: the PIN, back out, the
# PIN. Sets the PIN first (a throwaway emulator: never a phone someone uses)
# and clears it after. Writes everything it sees to run.log beside this file.
#
#   tool/store_vault_check/run.sh <adb serial>
set -u
serial=${1:?adb serial}
pin=1357
here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../packages/fhirant" && pwd)
log=$here/run.log
: > "$log"
say() { echo "$(date +%T) $*" | tee -a "$log"; }

adb -s "$serial" shell locksettings set-pin "$pin" >> "$log" 2>&1
say "pin set"

# Profile mode: the debug build carries a 198 MB kernel and installs at
# 326 MB, more than the emulator had free.
(cd "$app" && flutter drive --profile \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/store_vault_test.dart \
  -d "$serial" >> "$log" 2>&1; echo "TEST_EXIT $?" >> "$log") &

focus() {
  adb -s "$serial" shell dumpsys window 2>/dev/null |
    grep -m1 mCurrentFocus | tr -d '\r'
}

# A prompt is up when the test has started (VAULT_STATUS) and the focused
# window is no longer fhirant's own.
answer() {
  local how=$1 n=$2
  for _ in $(seq 1 600); do
    grep -q TEST_EXIT "$log" && return 1
    f=$(focus)
    if grep -q VAULT_STATUS "$log" && [[ -n "$f" && "$f" != *dev.fhirfli.fhirant* ]]; then
      say "prompt $n: $f"
      sleep 1
      if [[ $how == pin ]]; then
        adb -s "$serial" shell input text "$pin"
        adb -s "$serial" shell input keyevent 66
      else
        adb -s "$serial" shell input keyevent 4
      fi
      say "prompt $n answered: $how"
      # Answered when that prompt's window has gone: fhirant is in front
      # again, or the next prompt already is (a new window).
      for _ in $(seq 1 60); do
        [[ "$(focus)" != "$f" ]] && return 0
        sleep 1
      done
      say "prompt $n: focus did not come back"
      return 1
    fi
    sleep 1
  done
  return 1
}

answer pin 1 && answer back 2 && answer pin 3
for _ in $(seq 1 300); do grep -q TEST_EXIT "$log" && break; sleep 1; done
adb -s "$serial" shell locksettings clear --old "$pin" >> "$log" 2>&1
say "pin cleared"
grep -E "VAULT_|TEST_EXIT|All tests passed|Some tests failed|passed|failed" "$log"
