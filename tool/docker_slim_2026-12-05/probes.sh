#!/usr/bin/env bash
# The one-off checks behind RESULTS.md, as run 2026-12-05.
#   probes.sh rustup   <fhirant checkout>   -> rustup_probe.log
#   probes.sh layout                        -> runtime_layout.log
#   probes.sh stage    <fhirant checkout>   -> buildstage.log (build stage)
#   probes.sh wget                          -> wget_exit_codes.log (image fhirant-test, from test_docker.sh)
set -u
here=$(cd "$(dirname "$0")" && pwd)
case $1 in
rustup)
  docker run --rm -v "$2/packages/fhirant_crypto/rust:/crate:ro" dart:stable bash -c '
apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends curl >/dev/null 2>&1
export RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none --no-modify-path >/dev/null 2>&1
rustup --version
rustup toolchain install 1.100.1 --profile minimal 2>&1 | tail -2
echo "AFTER INSTALL: $(rustup +1.100.1 target list --installed | tr "\n" " ")"
cd /crate && rustup show active-toolchain
echo "AFTER SHOW IN CRATE: $(rustup +1.100.1 target list --installed | tr "\n" " ")"
' > "$here/rustup_probe.log" 2>&1 ;;
layout)
  docker run --rm dart:stable bash -c 'find /runtime -maxdepth 4 | sort; ls -la /lib /lib64; ldd --version | head -1; ls -la /lib/x86_64-linux-gnu/libgcc_s.so.1' > "$here/runtime_layout.log" 2>&1 ;;
stage)
  (cd "$2" && docker build -q --target build -t fhirant-measure:buildstage .) > "$here/buildstage.log" 2>&1
  docker run --rm fhirant-measure:buildstage bash -c 'du -sh /opt/rustup /root/.rustup /root/.cargo; ls /root/.rustup/toolchains/*/lib/rustlib/; grep -A1 targets /app/packages/fhirant_crypto/rust/rust-toolchain.toml; ls -la /runtime/lib/*/' >> "$here/buildstage.log" 2>&1 ;;
wget)
  out=$here/wget_exit_codes.log; : > "$out"
  docker run --rm --entrypoint /bin/busybox fhirant-test wget -q -O - http://localhost:8080/health >>"$out" 2>&1; echo "refused: exit $?" >> "$out"
  docker run -d --name wgetprobe -e FHIRANT_ENCRYPTION_KEY=k --entrypoint /app/bin/server fhirant-test --dev-mode --port 8080 --db-path /data >/dev/null
  until docker exec wgetprobe /bin/busybox wget -q -O /dev/null http://localhost:8080/health 2>/dev/null; do sleep 2; done
  docker exec wgetprobe /bin/busybox wget -q -O - http://localhost:8080/no-such-route >>"$out" 2>&1; echo "404 route: exit $?" >> "$out"
  docker exec wgetprobe /bin/busybox wget -q -O - http://localhost:8080/health >>"$out" 2>&1; echo "health: exit $?" >> "$out"
  docker exec wgetprobe /bin/busybox wget -q -T 1 -O - http://10.255.255.1/ >>"$out" 2>&1; echo "timeout: exit $?" >> "$out"
  docker rm -f wgetprobe >/dev/null
  docker image inspect fhirant-test --format '{{.Size}}' >> "$out" ;;
esac
