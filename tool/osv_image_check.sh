#!/bin/bash
# Checks the Debian packages in the server image against the OSV
# vulnerability database. CI runs it in the `docker` job on the image
# test_docker.sh built.
#
# The image is built from scratch and ships only libc6, ca-certificates and
# libgcc-s1 from Debian (Dockerfile); their versions are recorded in
# /var/lib/dpkg/status.d so a scanner can see them. The check fails if any
# of the three is not found: a scan that sees no package checks nothing.
#
# It fails on an advisory Debian has fixed for this Debian release: a Debian
# Security Advisory (DSA-...), or any advisory whose fixed version is a
# stable update of this release (+deb13uN on Debian 13). Advisories with no
# fix in this release (Debian leaves many low-impact ones unfixed in stable)
# are listed and do not fail it: there is nothing to upgrade to.
#
# Not covered: busybox (a static binary with no package record; only the
# health check runs it) and the server's own compiled code, whose Dart and
# Rust dependencies tool/osv_check.sh checks.
#
# Usage: tool/osv_image_check.sh IMAGE:TAG   Output: .dart_tool/osv-image
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=${1:?usage: tool/osv_image_check.sh IMAGE:TAG}
OUT=${OSV_OUT:-$ROOT/.dart_tool/osv-image}
mkdir -p "$OUT"
. "$ROOT/tool/osv_scanner.sh"
BIN=$(osv_scanner_bin "$OUT") || exit 2

"$BIN" scan image --all-packages --format json "$IMAGE" > "$OUT/scan.json" 2> "$OUT/scan.log"
status=$?
if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
  echo "FAIL: OSV-Scanner exited $status; see $OUT/scan.log"
  exit 2
fi

python3 - "$OUT/scan.json" <<'EOF'
import json
import re
import sys

EXPECTED = {'libc6', 'ca-certificates', 'libgcc-s1'}


def blocking(ecosystem, vuln):
    """Why [vuln] must fail the check, or None: Debian fixed it here."""
    if vuln['id'].startswith('DSA-'):
        return 'Debian Security Advisory'
    m = re.fullmatch(r'Debian:(\d+)', ecosystem or '')
    if not m:
        return None
    stable_update = re.compile(r'\+deb%su\d+' % m.group(1))
    for affected in vuln.get('affected', []):
        for rng in affected.get('ranges', []):
            for event in rng.get('events', []):
                fixed = event.get('fixed', '')
                if stable_update.search(fixed):
                    return 'fixed in ' + fixed
    return None


def check(report):
    seen, failures, listed = set(), [], []
    for result in report.get('results', []):
        for pkg in result.get('packages', []):
            p = pkg['package']
            name = p.get('os_package_name') or p['name']
            seen.add(name)
            for v in pkg.get('vulnerabilities', []):
                why = blocking(p.get('ecosystem'), v)
                line = f"{name} {p['version']} {v['id']}"
                (failures if why else listed).append(
                    line + (f' ({why})' if why else ''))
    return seen, failures, listed


# Self-test of the rule, before it is trusted on the real report.
probe = {'results': [{'packages': [
    {'package': {'name': 'glibc', 'os_package_name': 'libc6',
                 'version': '2.41-12+deb13u5', 'ecosystem': 'Debian:13'},
     'vulnerabilities': [
         {'id': 'DSA-6693-1'},
         {'id': 'DEBIAN-CVE-X', 'affected': [{'ranges': [{'events': [
             {'introduced': '0'}, {'fixed': '2.41-12+deb13u6'}]}]}]},
         {'id': 'DEBIAN-CVE-Y', 'affected': [{'ranges': [{'events': [
             {'introduced': '0'}, {'fixed': '2.43-8'}]}]}]},
         {'id': 'DEBIAN-CVE-Z'}]}]}]}
_, f, l = check(probe)
assert len(f) == 2 and len(l) == 2, (f, l)
print('self-test: the rule fails a DSA and a +deb13u fix, lists the rest',
      flush=True)

seen, failures, listed = check(json.load(open(sys.argv[1])))
missing = EXPECTED - seen
print('packages seen: ' + ', '.join(sorted(seen)), flush=True)
for line in listed:
    print('no fix in this release: ' + line, flush=True)
for line in failures:
    print('FIXED UPSTREAM, NOT IN IMAGE: ' + line, flush=True)
if missing:
    print('FAIL: the scan did not see ' + ', '.join(sorted(missing)),
          flush=True)
    sys.exit(2)
if failures:
    print(f'FAIL: {len(failures)} advisories Debian has fixed', flush=True)
    sys.exit(1)
print('PASS: no advisory with a fix in this Debian release', flush=True)
EOF
