#!/usr/bin/env bash
# The same toolchain with only the Linux x86_64 target the server image
# runs on, for comparison with split.sh's 10-target fetch.
#   host_only.sh <out.log>
out=$1
docker run --rm dart:stable bash -c '
apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends curl bc >/dev/null 2>&1
export RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none --no-modify-path >/dev/null 2>&1
s=$(date +%s.%N); rustup toolchain install 1.100.1 --profile minimal >/dev/null 2>&1
echo "STEP $(echo "$(date +%s.%N) - $s" | bc) s: rustup toolchain install 1.100.1 (host target only)"
echo "TARGETS $(rustup +1.100.1 target list --installed | tr "\n" " ")"
echo "RUSTUP_SIZE $(du -sh /opt/rustup | cut -f1)"
' > "$out" 2>&1
echo "exit $?" >> "$out"
