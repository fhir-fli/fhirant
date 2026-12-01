#!/usr/bin/env bash
# Build time and APK size, before and after a change, each from a fresh
# `git worktree` (no build cache of the app; Cargo's crate download cache
# in ~/.cargo is shared). Release APK, all three Android ABIs, signed with
# the key in packages/fhirant/android/key.properties.
#
#   measure_build.sh <out_dir> <label>:<commit> [<label>:<commit> ...]
#
# Builds in the order given (run it twice, in both orders, to see the order
# effect: the first build also warms Gradle's caches). Appends to
# <out_dir>/builds.tsv one line per build as it finishes; writes the build
# logs and each APK's native library listing, named by label.
set -u
out=$(realpath "$1"); shift
repo=$(git rev-parse --show-toplevel)
mkdir -p "$out"
[ -f "$out/builds.tsv" ] || printf 'label\tcommit\tbuild_s\texit\tapk_bytes\n' > "$out/builds.tsv"
export PATH="$HOME/.cargo/bin:$PATH"
for pair in "$@"; do
  label=${pair%%:*}; commit=${pair#*:}
  wt="$HOME/.cache/claude-tmp/fhirant-buildtime-${label%%-*}"
  git -C "$repo" worktree remove --force "$wt" 2>/dev/null
  git -C "$repo" worktree add --detach "$wt" "$commit" > "$out/$label.worktree.log" 2>&1
  cp "$repo/packages/fhirant/android/key.properties" "$repo/packages/fhirant/android/local.properties" "$wt/packages/fhirant/android/"
  app="$wt/packages/fhirant"
  ( cd "$app" && flutter pub get ) > "$out/$label.pubget.log" 2>&1
  start=$(date +%s.%N)
  ( cd "$app" && flutter build apk --release ) > "$out/$label.build.log" 2>&1
  code=$?
  end=$(date +%s.%N)
  apk="$app/build/app/outputs/flutter-apk/app-release.apk"
  size=$(stat -c %s "$apk" 2>/dev/null || echo NA)
  unzip -l "$apk" 'lib/*' > "$out/$label.libs.txt" 2>&1
  # The APK (about 250 MB) is kept outside the repo, for installing.
  mkdir -p "$HOME/.cache/claude-tmp/fhirant-apks"
  [ -f "$apk" ] && cp "$apk" "$HOME/.cache/claude-tmp/fhirant-apks/$label.apk"
  printf '%s\t%s\t%.1f\t%s\t%s\n' "$label" "$commit" "$(echo "$end - $start" | bc)" "$code" "$size" >> "$out/builds.tsv"
done
