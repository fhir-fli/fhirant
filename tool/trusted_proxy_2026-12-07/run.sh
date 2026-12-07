#!/usr/bin/env bash
# Whose address fhirant records behind Caddy, with and without
# --trusted-proxy (hipaa-program risk plan item 3).
#
# Caddy 2.11.9 runs on the host network (no Docker network is made) at
# https://<this machine's LAN address>:18443 with its own local certificate,
# passing requests to fhirant on 127.0.0.1:18090. curl calls Caddy from the
# LAN address with a faked "X-Forwarded-For: 7.7.7.7". fhirant runs twice
# from source: without --trusted-proxy, then with --trusted-proxy 127.0.0.1
# (Caddy's address as fhirant sees it). Each run's request log line names
# the address fhirant used. Output: result.txt, one line per step.
#
#   tool/trusted_proxy_2026-12-07/run.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
server=$here/../../packages/fhirant_server
work=$(mktemp -d "${TMPDIR:-$HOME/.cache/claude-tmp}/claude-proxy-XXXX")
out=$here/result.txt
: > "$out"
say() { echo "$*" | tee -a "$out"; }
ip=$(ip -4 route get 1.1.1.1 | grep -o 'src [0-9.]*' | cut -d' ' -f2)

cat > "$work/Caddyfile" <<CADDY
{
	http_port 18089
	https_port 18443
	admin off
}
https://$ip:18443 {
	tls internal
	reverse_proxy 127.0.0.1:18090
}
CADDY
docker run -d --name fhirant-proxy-check --network host \
  -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2.11.9 > /dev/null
trap 'docker rm -f fhirant-proxy-check > /dev/null 2>&1 || true' EXIT
until ss -ltn | grep -q ':18443 '; do sleep 1; done
say "caddy 2.11.9 at https://$ip:18443 -> 127.0.0.1:18090"

run() { # name, then fhirant's extra arguments
  local n=$1; shift
  mkdir -p "$work/db-$n"
  (cd "$server" && FHIRANT_ENCRYPTION_KEY="proxy-check-key-$n-$$" \
    FHIRANT_JWT_SECRET="proxy-check-jwt-$n-$$" \
    exec dart run bin/server.dart --port 18090 --db-path "$work/db-$n" \
    --spec-path assets/fhir_spec "$@" > "$work/server-$n.log" 2>&1) &
  until grep -qE 'Server running|Failed to start' "$work/server-$n.log"; do
    sleep 2
  done
  # `dart run` starts the server as a child: stop the process that holds
  # the port, not the launcher.
  local vm
  vm=$(ss -ltnp | grep ':18090 ' | grep -o 'pid=[0-9]*' | cut -d= -f2)
  local code
  code=$(curl -sk --interface "$ip" -o /dev/null -w '%{http_code}' \
    -H 'X-Forwarded-For: 7.7.7.7' "https://$ip:18443/metadata")
  sleep 1
  say "$n (fhirant args: ${*:-none}): HTTP $code; fhirant logged" \
    "$(grep 'GET /metadata' "$work/server-$n.log" | grep -o 'from [^"]*')"
  kill "$vm"
  until ! ss -ltn | grep -q ':18090 '; do sleep 1; done
}
run before
run after --trusted-proxy 127.0.0.1
say "caller's real address: $ip; faked header: 7.7.7.7"
