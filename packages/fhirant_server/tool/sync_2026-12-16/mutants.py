#!/usr/bin/env python3
"""Mutation check of the person sync tests (Grey 2026-12-16: a phone syncs
as the people on it; each version goes up as the person who saved it, once
an administrator approves them on that phone): each mutant breaks one rule;
a test must fail on it. Appends one line per mutant to mutants.txt beside
this script, with the failing tests under it, flushed as it goes; restores
each file after. Run from packages/fhirant_server:
python3 tool/sync_2026-12-16/mutants.py [name ...]."""
import os, pathlib, shutil, subprocess, sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TESTS = [
    'test/integration/restore_people_test.dart',
    'test/integration/person_sign_in_test.dart',
    'test/integration/main_server_sync_test.dart',
    'test/integration/device_join_test.dart',
    'test/integration/sync_chain_test.dart',
]
DB = '../fhirant_db/lib/db/fhirant_db.dart'
# A mutant of the store runs the store's own test of it too.
DB_TESTS = ['test/unit/people_on_phones_test.dart']
M = [
    ('waiting-is-approved', 'lib/src/auth/person_grant.dart',
     '  switch (status) {', '  switch (PersonPhoneStatus.approved) {'),
    ('phone-is-a-person', 'lib/src/auth/person_grant.dart',
     '      !_personId.hasMatch(person) ||\n      person == client.clientId) {',
     '      !_personId.hasMatch(person)) {'),
    ('any-app-vouches', 'lib/src/auth/client_credentials.dart',
     '      (forPerson && !client.device)) {', '      false) {'),
    ('one-run-per-record', 'lib/src/sync/sync_job.dart',
     '      final saver = upAs == null ? null : savers?[versionId];',
     '      final saver = upAs == null ? null : savers?.values.first;'),
    ('waiting-forgotten', 'lib/src/sync/sync_job.dart',
     '      for (final k in waitingBefore)\n        if (!_typeSkipped(k)) k,',
     ''),
    ('waiting-not-kept', 'lib/src/sync/sync_job.dart',
     '    await db.setSyncWaiting(peer, _waiting);',
     '    await db.setSyncWaiting(peer, const {});'),
    ('held-record-taken-down', 'lib/src/sync/sync_job.dart',
     '    }.difference(_waiting).toList()', '    }.toList()'),
    ('refused-write-is-failure', 'lib/src/sync/sync_job.dart',
     '        if (r.status == 403 && upAs != null) {',
     '        if (false) {'),
    ('refused-send-is-failure', 'lib/src/sync/sync_job.dart',
     '      if (upAs != null && _statusOf(e) == 403) {', '      if (false) {'),
    ('later-run-after-failed', 'lib/src/sync/sync_job.dart',
     '            stopped.addAll(batch.map((b) => b.key).where((k) => !sent(k)));',
     '            sent.toString();'),
    ('down-as-anyone', 'lib/src/sync/main_server_sync.dart',
     '        if (e != null && readsAll.contains(p.id)) {',
     '        if (e != null) {'),
    ('no-saver-from-token', 'lib/src/middlewares/auth_middleware.dart',
     '                zoneValues: {savedByZoneKey: person},',
     '                zoneValues: const {},'),
    ('no-saver-above', 'lib/src/fhirant_server.dart',
     '              zoneValues: {savedByZoneKey: person is String ? person : null},',
     '              zoneValues: const {},'),
    ('no-saver-on-list', DB,
     '        await _recordSaver(r, person);', '        r.toString();'),
    ('no-saver-on-delete', DB,
     "          await setVersionSaver('${resourceType.name}/$id', version, person);",
     '          version.toString();'),
    ('held-dropped-on-failure', 'lib/src/sync/sync_job.dart',
     '        if (newest != null && pairs[k]?.local != newest) _waiting.add(k);',
     '        newest.toString();'),
    ('pair-not-in-commit', 'lib/src/sync/sync_job.dart',
     '        await db.setSyncPair(\n          peer,\n          v.key,\n          local: versionId,\n          remote: rec.versionId,\n        );\n',
     ''),
    ('restore-brings-approvals', DB, "    'person_phones',\n    'version_savers',\n    'sync_waiting',\n", ''),
    ('person-grant-invalid-client', 'lib/src/auth/client_credentials.dart',
     "  final bad = forPerson ? 'invalid_grant' : 'invalid_client';",
     "  const bad = 'invalid_client';"),
    ('held-unread-with-null-pair', 'lib/src/sync/sync_job.dart',
     '          if (waitingBefore.contains(k) ||\n              pairs[k] == null ||',
     '          if (pairs[k] == null ||'),
    ('restore-leaves-orphan-approval', DB,
     "          \"UPDATE main.person_phones SET status = 'waiting', decided = NULL \"",
     "          \"UPDATE main.person_phones SET status = status \""),
    ('join-keeps-records', 'lib/src/auth/device_join.dart',
     'const List<String> deviceJoinScopes = [auditForwardScope];',
     "const List<String> deviceJoinScopes = [auditForwardScope, 'system/*.cruds'];"),
]
only = sys.argv[1:]
out = open(HERE / 'mutants.txt', 'a')
for name, f, a, b in M:
    if only and name not in only:
        continue
    p = (ROOT / f).resolve()
    bak = p.with_suffix(p.suffix + '.bak')
    shutil.copy(p, bak)
    s = p.read_text()
    if s.count(a) != 1:
        print(name, 'PATTERN NOT FOUND ONCE', file=out, flush=True)
        os.remove(bak)
        continue
    p.write_text(s.replace(a, b, 1))
    try:
        r = subprocess.run(['dart', 'test', *TESTS], cwd=ROOT,
                           capture_output=True, text=True, timeout=1500,
                           env={**os.environ,
                                'TMPDIR': str(ROOT / '.dart_tool' / 'tmp')})
        fails = [l for l in r.stdout.splitlines() if l.rstrip().endswith('[E]')]
        if f == DB:
            d = subprocess.run(['dart', 'test', *DB_TESTS],
                               cwd=ROOT.parent / 'fhirant_db',
                               capture_output=True, text=True, timeout=900)
            fails += [l for l in d.stdout.splitlines()
                      if l.rstrip().endswith('[E]')]
        print(name, 'exit', r.returncode, 'failed', len(fails), file=out,
              flush=True)
        for l in fails:
            print('   ', l.split(': ', 1)[-1][:150], file=out, flush=True)
    finally:
        shutil.move(bak, p)
