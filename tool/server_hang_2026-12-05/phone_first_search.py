#!/usr/bin/env python3
"""Phone timing of the first search after Start against the second.

  phone_first_search.py <out.tsv> <label> <tries>

Each try: force-stop, open, tap Start, wait for /health, then
GET /Patient?family=timing twice, one after the other. The first search
on a fresh connection loads the uploaded search parameters; the second
does not. Times are the client's, over adb forward + HTTPS. One line per
try, flushed. Experimentation mode.
"""
import sys
import time

from phone_race import call, sh, start_fresh


def main():
    out, label, tries = sys.argv[1], sys.argv[2], int(sys.argv[3])
    hdr = {"accept": "application/fhir+json"}
    for t in range(1, tries + 1):
        up = start_fresh()
        if up is None:
            line = f"{label}\t{t}\tnot-up\t\t\t"
        else:
            time.sleep(3)
            h = call("GET", "/health", timeout=10)
            s1 = call("GET", "/Patient?family=timing", None, hdr, timeout=30)
            s2 = call("GET", "/Patient?family=timing", None, hdr, timeout=30)
            line = (f"{label}\t{t}\t{h[0]}\t{h[1]:.3f}\t{s1[0]}\t{s1[1]:.3f}"
                    f"\t{s2[0]}\t{s2[1]:.3f}")
        with open(out, "a") as f:
            f.write(line + "\n")
        print(line, flush=True)
        sh("python3", "../device_checks/ui.py", "tap", "Close")


if __name__ == "__main__":
    main()
