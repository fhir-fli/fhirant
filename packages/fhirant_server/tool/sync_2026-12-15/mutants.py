#!/usr/bin/env python3
"""Mutation check of the $sync tests (the level above decides, Grey
2026-12-15): each mutant breaks one rule or fix; a test must fail on it.
Appends one line per mutant to mutants.txt beside this script, with the
failing tests under it, flushed as it goes; restores each file after.
Run from packages/fhirant_server: python3 tool/sync_2026-12-15/mutants.py
[name ...]."""
import os, pathlib, shutil, subprocess, sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TESTS = [
    'test/integration/sync_chain_test.dart',
    'test/sync/decide_test.dart',
    'test/integration/server_sync_test.dart',
    'test/integration/sync_lease_test.dart',
    'test/integration/every_route_meets_the_storage_floor_test.dart',
]
M=[
 ('field-later-flipped','lib/src/sync/decide.dart','if (heldAt == null || at > heldAt) {','if (heldAt == null || at < heldAt) {'),
 ('no-skip-local-changed','lib/src/sync/sync_job.dart','            !current.spec &&\n            pair?.local != current.versionId) {','            false) {'),
 ('no-times-down','lib/src/sync/sync_job.dart','          times: rec.times.toJson(),\n        );\n        versionIds[v.key] = versionId;','          times: RecordTimes.none.toJson(),\n        );\n        versionIds[v.key] = versionId;'),
 ('order-field-by-field','lib/src/sync/decide.dart',"  'Location',\n};","  'Location',\n  'MedicationRequest',\n};"),
 ('no-lost-into-history','lib/src/sync/decide.dart','        (json: upJson, times: _overlay(held.times, up, upJson)),\n        if (!sameContent(merged, upJson))','        if (!sameContent(merged, upJson))'),
 ('down-ignores-sentUp','lib/src/sync/sync_job.dart','      ...activeHere,\n    }.toList()','    }.toList()'),
 ('no-createdAt-news','lib/src/sync/decide.dart','      (up.createdAt != null && !held.present);','      false;'),
 ('pair-remote-at-upload','lib/src/sync/sync_job.dart','          remote: pairs[b.key]?.remote,','          remote: r.versionId ?? pairs[b.key]?.remote,'),
 ('no-lost-here-check','lib/src/sync/sync_job.dart','              (wholeHere != null && pairs[k]!.local != wholeHere[k]?.versionId))','              false)'),
 ('no-saved-since-check','lib/src/sync/sync_job.dart','              await _savedSince(key, current.versionId)) {','              false) {'),
 ('no-made-goes-up','lib/src/sync/sync_job.dart','      final made = before == null || before.deletedAt != null;','      const made = false;'),
 ('upper-never-batches','lib/src/sync/upper_side.dart','  final written = toWrite.length > 1 &&','  final written = false &&'),
 ('sync-down-needs-floor','lib/src/services/storage_floor.dart',"  r'$sync-down',\n};","};"),
 ('delete-always-loses','lib/src/sync/decide.dart','    if (deletedAt > held.times.latest) {','    if (false) {'),
]
only = sys.argv[1:]
out = open(HERE / 'mutants.txt', 'a')
for name, f, a, b in M:
    if only and name not in only:
        continue
    p = ROOT / f
    bak = p.with_suffix(p.suffix + '.bak')
    shutil.copy(p, bak)
    s = p.read_text()
    if a not in s:
        print(name, 'PATTERN NOT FOUND', file=out, flush=True)
        os.remove(bak)
        continue
    p.write_text(s.replace(a, b, 1))
    try:
        r = subprocess.run(['dart', 'test', *TESTS], cwd=ROOT,
                           capture_output=True, text=True, timeout=900,
                           env={**os.environ,
                                'TMPDIR': str(ROOT / '.dart_tool' / 'tmp')})
        fails = [l for l in r.stdout.splitlines() if l.rstrip().endswith('[E]')]
        print(name, 'exit', r.returncode, 'failed', len(fails), file=out,
              flush=True)
        for l in fails:
            print('   ', l.split(': ', 1)[-1][:150], file=out, flush=True)
    finally:
        shutil.move(bak, p)
