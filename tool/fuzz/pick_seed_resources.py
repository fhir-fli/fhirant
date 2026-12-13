#!/usr/bin/env python3
"""Picks the fuzz seed resources: the smallest published example of each
resource type, from the FHIR R4B examples archive (examples-json.zip, from
the specification's Downloads page; CC0, license.html 2.20.2, read
2026-12-12: "This document is licensed under Creative Commons "No Rights
Reserved" ( CC0 )").

Usage: pick_seed_resources.py EXAMPLES_JSON_ZIP OUT_NDJSON

Only examples of at most MAX_BYTES (compact JSON) are kept, because the
fuzzer's inputs are capped (tool/fuzz/run.sh --max-len). A type whose
smallest example is larger is listed on stderr and left out.
"""
import json
import sys
import zipfile

MAX_BYTES = 6000

src, out = sys.argv[1], sys.argv[2]
best = {}
with zipfile.ZipFile(src) as z:
    names = [n for n in z.namelist() if n.endswith('.json')]
    for n in names:
        try:
            r = json.loads(z.read(n))
        except ValueError:
            continue
        t = r.get('resourceType') if isinstance(r, dict) else None
        if not t:
            continue
        text = json.dumps(r, separators=(',', ':'), ensure_ascii=False)
        if t not in best or len(text) < len(best[t][1]):
            best[t] = (n, text)
print(f'{len(names)} files, {len(best)} resource types', file=sys.stderr, flush=True)
kept = 0
with open(out, 'w') as fh:
    for t in sorted(best):
        n, text = best[t]
        if len(text.encode()) > MAX_BYTES:
            print(f'left out {t}: smallest example {n} is '
                  f'{len(text.encode())} bytes', file=sys.stderr, flush=True)
            continue
        fh.write(text + '\n')
        fh.flush()
        kept += 1
print(f'kept {kept}', file=sys.stderr, flush=True)
