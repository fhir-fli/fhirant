#!/usr/bin/env bash
# The shipped docker-compose.yml, end to end: Caddy in front of fhirant on
# the edge network, fhirant started with --trusted-proxy 172.30.80.2
# (hipaa-program risk plan item 3).
#
# Starts the whole file (fhirant, Caddy, ClamAV) with FHIRANT_DOMAIN=localhost
# under its own project name, then from this machine:
#   1. HTTPS through Caddy with a faked "X-Forwarded-For: 7.7.7.7": fhirant's
#      request log must name the address Caddy saw, not 7.7.7.7 and not
#      Caddy's own 172.30.80.2.
#   2. Plain HTTP on port 80: Caddy must redirect to HTTPS.
#   3. Port 8080 on this machine: must refuse (fhirant is not published).
# Removes the containers, both networks and the volumes on exit.
# Output: compose_result.txt, one line per step.
#
#   tool/trusted_proxy_2026-12-07/compose_run.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$here/../..
out=$here/compose_result.txt
: > "$out"
say() { echo "$*" | tee -a "$out"; }
export FHIRANT_DOMAIN=localhost
export FHIRANT_ENCRYPTION_KEY="compose-check-key-$$-$RANDOM$RANDOM"
export FHIRANT_JWT_SECRET="compose-check-jwt-$$-$RANDOM$RANDOM"
dc() { docker compose -p fhirant-proxycheck -f "$repo/docker-compose.yml" "$@"; }
trap 'dc down -v --remove-orphans > /dev/null 2>&1 || true' EXIT

say "$(date -Is) compose up (build)"
dc up -d --build > "$here/compose_build.log" 2>&1
say "$(date -Is) up; waiting for fhirant"
for _ in $(seq 1 180); do
  dc logs fhirant 2>&1 | grep -qE 'Server running|Failed to start' && break
  sleep 2
done
dc logs fhirant 2>&1 | grep -qE 'Server running' || {
  say "fhirant did not start"; dc logs fhirant > "$here/compose_fhirant.log" 2>&1; exit 1; }
for _ in $(seq 1 30); do
  curl -sk -o /dev/null https://localhost/metadata && break
  sleep 2
done

caddy_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' fhirant-proxycheck-caddy-1)
gateway=$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' fhirant-proxycheck_edge)
fhirant_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' fhirant-proxycheck-fhirant-1)
say "caddy at $caddy_ip; fhirant at $fhirant_ip; edge network gateway $gateway"

code=$(curl -sk -o /dev/null -w '%{http_code}' -H 'X-Forwarded-For: 7.7.7.7' https://localhost/metadata)
sleep 1
logged=$(dc logs fhirant 2>&1 | grep 'GET /metadata' | tail -1 | grep -o 'from [^" ]*' || true)
say "1. https://localhost/metadata with X-Forwarded-For 7.7.7.7: HTTP $code; fhirant logged $logged"

redirect=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://localhost/metadata)
say "2. http://localhost/metadata: $redirect"

if curl -s -o /dev/null --max-time 5 http://localhost:8080/metadata; then
  say "3. http://localhost:8080: ANSWERED (fhirant is published)"
else
  say "3. http://localhost:8080: refused (curl exit $?)"
fi
# The bootstrap token of this throwaway server is blanked before saving.
dc logs fhirant 2>&1 | sed -E 's/(body field\):\\n)[^\\]+/\1<removed>/' \
  > "$here/compose_fhirant.log"
say "$(date -Is) done; compose down -v follows"
