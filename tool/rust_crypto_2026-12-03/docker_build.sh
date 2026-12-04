#!/usr/bin/env bash
# Builds the server image from <checkout> with no cache and records the
# wall time and image size: one line appended to <out>.tsv, the build log
# beside it. Usage: docker_build.sh <label> <checkout> <out-prefix>
set -euo pipefail
label=$1; src=$2; out=$3
tag="fhirant-measure:$label"
start=$(date +%s.%N)
docker build --no-cache --progress=plain -t "$tag" "$src" > "$out.$label.log" 2>&1
status=$?
end=$(date +%s.%N)
size=$(docker image inspect "$tag" --format '{{.Size}}')
printf '%s\t%s\t%.1f\t%s\n' "$label" "$(git -C "$src" rev-parse --short HEAD)" \
  "$(echo "$end - $start" | bc)" "$size" >> "$out.tsv"
echo "done $label status=$status"
