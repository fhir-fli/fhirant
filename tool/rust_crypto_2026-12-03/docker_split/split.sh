#!/usr/bin/env bash
# Where the Docker build's extra minute goes: in dart:stable (the
# Dockerfile's build stage), with the crate mounted read-only, times
# (1) rustup itself, (2) the toolchain rust-toolchain.toml pins, fetched
# on first use as the build hook does, (3) a release build of the crate.
# Also records which targets were fetched and the toolchain's size.
#   split.sh <out.log>   (run from the repo root)
out=$1
docker run --rm -v "$PWD/packages/fhirant_crypto/rust:/src:ro" dart:stable bash -c '
set -e
t() { local s=$(date +%s.%N); "$@" > /tmp/step.log 2>&1; local r=$?; echo "STEP $(echo "$(date +%s.%N) - $s" | bc) s: $*"; return $r; }
apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends curl clang bc >/dev/null
export RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
t sh -c "curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none --no-modify-path"
cp -r /src /work && cd /work
t rustup toolchain install
echo "TARGETS $(rustup target list --installed | tr "\n" " ")"
echo "RUSTUP_SIZE $(du -sh /opt/rustup | cut -f1)"
t cargo build --release
echo "CRATES $(grep -c "^name = " Cargo.lock)"
' > "$out" 2>&1
echo "exit $?" >> "$out"
