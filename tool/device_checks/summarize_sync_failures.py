#!/usr/bin/env python3
"""Counts the failures in a saved `GET /$sync-status` answer by resource
type and by message (entry numbers, quoted names and types folded).

  summarize_sync_failures.py SYNC_STATUS_JSON
"""
import collections
import json
import re
import sys

b = json.load(open(sys.argv[1]))
f = [p["valueString"] for p in b["parameter"] if p["name"] == "failure"]
print(len(f), "failures; by type:",
      collections.Counter(s.split("/")[0] for s in f).most_common(), flush=True)
c = collections.Counter()
for s in f:
    m = re.search(r'"diagnostics":"(.*?)"', s)
    d = m.group(1) if m else s
    d = re.sub(r"entry \d+", "entry N", d)
    d = re.sub(r"'[^']*'", "'X'", d)
    d = re.sub(r"on \w+", "on T", d)
    c[d] += 1
for k, v in c.most_common():
    print(v, k, flush=True)
