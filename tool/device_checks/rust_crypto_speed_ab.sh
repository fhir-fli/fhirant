#!/usr/bin/env bash
# Runs rust_crypto_speed.sh on each build in turn, installing it over the
# app first (-r -d: same store, same signing key). Order as on the laptop:
# new, old, old, new.
#
#   DEVCHECK_PASSWORD=... rust_crypto_speed_ab.sh <dir>
#
# APKs: ~/.cache/claude-tmp/fhirant-apks/{a61ec43,863d7f8}.apk, release
# builds of those commits.
set -u
dir=$1
here=$(cd "$(dirname "$0")" && pwd)
apks=$HOME/.cache/claude-tmp/fhirant-apks
for step in new1:a61ec43 old1:863d7f8 old2:863d7f8 new2:a61ec43; do
  label=${step%%:*}; commit=${step#*:}
  echo "$(date +%T) $label: install $commit" | tee -a "$dir/ab.log"
  adb install -r -d "$apks/$commit.apk" >> "$dir/ab.log" 2>&1 || { echo "install failed"; exit 1; }
  "$here/restart_server.sh" >> "$dir/ab.log" 2>&1 || { echo "server not up"; exit 1; }
  sleep 20  # let start-up work finish before timing
  "$here/rust_crypto_speed.sh" run "$dir" "$label" >> "$dir/ab.log" 2>&1
  echo "$(date +%T) $label: done" | tee -a "$dir/ab.log"
done
