#!/usr/bin/env python3
"""Median, min and max seconds per job for old (863d7f8) and new (a61ec43)
from rust_crypto_speed.sh's times.tsv. Writes <dir>/summary.tsv."""
import csv
import statistics
import sys

d = sys.argv[1]
rows = list(csv.DictReader(open(f"{d}/times.tsv"), delimiter="\t"))
jobs = list(dict.fromkeys(r["job"] for r in rows))
with open(f"{d}/summary.tsv", "w") as f:
    f.write("job\tbuild\truns\tnon_200\tmedian_s\tmin_s\tmax_s\n")
    for job in jobs:
        for build in ("old", "new"):
            rs = [r for r in rows if r["job"] == job and r["label"].startswith(build)]
            s = [float(r["seconds"]) for r in rs]
            bad = sum(r["status"] != "200" for r in rs)
            line = (f"{job}\t{build}\t{len(s)}\t{bad}\t{statistics.median(s):.3f}"
                    f"\t{min(s):.3f}\t{max(s):.3f}")
            f.write(line + "\n")
            f.flush()
            print(line, flush=True)
