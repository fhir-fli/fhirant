#!/usr/bin/env python3
"""One line per adopt trial: failed polls after the crash, the uptime just
before the app was opened and the lowest after, and the verdict.

    summarize_adopt.py <dir> <label> [<label> ...]
"""
import csv
import sys

d = sys.argv[1]
for label in sys.argv[2:]:
    ev = {e['event']: int(e['epoch_ms']) for e in
          csv.DictReader(open(f'{d}/{label}.events.tsv'), delimiter='\t')}
    polls = [(int(r['epoch_ms']), r['http'], r['uptime']) for r in
             csv.DictReader(open(f'{d}/{label}.polls.tsv'), delimiter='\t')]
    if 'app opened' not in ev:
        print(f'{label}\tvoid: the app was not opened', flush=True)
        continue
    crash, opened = ev['am crash'], ev['app opened']
    failed = sum(1 for t, h, _ in polls if t > crash and h != '200')
    # The server the crash ended answers until the crash lands; count only
    # answers after the first failed poll, i.e. the restarted service's.
    down = min((t for t, h, _ in polls if t > crash and h != '200'), default=None)
    before = [int(u) for t, h, u in polls
              if down is not None and down < t < opened and h == '200']
    after = [int(u) for t, h, u in polls if t > opened + 1500 and h == '200']
    failed_after_open = sum(1 for t, h, _ in polls if t > opened and h != '200')
    if not before:
        # Nothing answered between the crash and the open: no server to adopt.
        verdict = 'void: nothing served at the open'
    else:
        verdict = 'adopted' if after and min(after) > before[-1] else 'taken over'
    print(f'{label}\tfailed polls after crash {failed}\tuptime at open {before[-1] if before else None}'
          f'\tlowest uptime from open+1.5 s {min(after) if after else None}'
          f'\tfailed polls after open {failed_after_open}\t{verdict}', flush=True)
