#!/usr/bin/env bash
# Format, analyze and test every package, as CI's build job does; one
# line per step to gates.tsv, each package's log beside it.
cd "$(dirname "$0")/../.."
export PATH=$HOME/.cargo/bin:$PATH TMPDIR=$HOME/.cache/claude-tmp/disktmp
out=tool/rust_crypto_2026-12-03
printf 'package\tstep\texit\n' > $out/gates.tsv
for d in packages/*/; do
  pkg=$(basename "$d")
  if grep -qE '^[[:space:]]+sdk:[[:space:]]*flutter[[:space:]]*$' "${d}pubspec.yaml"; then tool=flutter; else tool=dart; fi
  log=$out/gates.$pkg.log
  ( cd "$d"; $tool pub get ) > "$log" 2>&1; printf '%s\tpub get\t%s\n' "$pkg" $? >> $out/gates.tsv
  dirs=$(cd "$d"; for f in lib test bin tool; do [ -d "$f" ] && echo "$f"; done)
  ( cd "$d"; dart format --output=none --set-exit-if-changed $dirs ) >> "$log" 2>&1; printf '%s\tformat\t%s\n' "$pkg" $? >> $out/gates.tsv
  ( cd "$d"; $tool analyze ) >> "$log" 2>&1; printf '%s\tanalyze\t%s\n' "$pkg" $? >> $out/gates.tsv
  ( cd "$d"; $tool test ) >> "$log" 2>&1; printf '%s\ttest\t%s\n' "$pkg" $? >> $out/gates.tsv
done
echo gates-done >> $out/gates.tsv
