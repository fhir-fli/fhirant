# R3 phone check, 2026-12-10 (phone: release APK of aa617d4; script: main adf71da)

Waited for the phone until no other job used it (wait_phone_free.sh, free 19:25).
Grey entered the phone's code to open fhirant's store (Secure mode); the server was running.

- check-stale-script: my worktree's main was a day old (script without the phone sign-in);
  registration 401. Redone.
- check: setup PASS 19:43:02. Patient r3-screen-off saved 19:43:05 (200, not 201: try 2 on
  12-09 had saved it already), screen off 19:43:05, on the cloud at 19:44:24 (78 s, polled
  every 15 s). But it went up inside the first upload, which started with the server at
  19:38:55 (records_last_attempt) while the screen was on, so this does not show the
  5-minute timer firing with the screen off.
- FOUND: that first upload sent the phone's copy of the FHIR specification (the 4,212
  resources every fhirant loads, tagged spec). The cloud server.log shows 844 refused
  requests: two 500-entry transactions (19:44:26 and 19:45:20, each failing at entry 499),
  then 421 SearchParameters each refused twice (a 1-entry transaction, then a PUT; 403, a
  device may not write a SearchParameter), of the 1,414 the specification ships, reached
  before the run was stopped. Of the
  265 POST 200s, 2 were transactions of 501 and 500 entries, 262 single-entry transactions
  and 1 an access-log batch whose 19 entries all failed. One POST got 429 (rate limit). This cloud had no specification
  loaded, so its CodeSystems were created by the upload (version 1), not overwritten. The
  upload was still going at 19:44:50 with 1,535 access-log records waiting. Same defect as
  the one found 2026-11-29 and not fixed then. Fix (PR #168): sync leaves spec-tagged
  resources alone, as $export and $backup do; an edit wins over the other side's untouched
  copy; a device's sync leaves SearchParameters alone.
- FOUND (laptop setup, not the product): the cloud had no specification loaded (--spec-path
  missing, default /app/fhir_spec is the Docker path), so it refused the phone's access log:
  422 "No StructureDefinition found for resourceType: AuditEvent". Script now passes it.
- Stopped 19:45 (the cloud log runs to 19:45:41): receiver cleared on the phone, cloud stopped. Next: install the fixed build,
  then screen-off and Doze runs with a new patient id each.

## After the fix (phone: release APK of PR #168's last commit; script below)

Grey entered the phone code again (a new install locks the store). check-run1-spec-sent holds
the run above; check holds these.
- setup 21:29 PASS; the cloud now loads its own specification. No write refused after setup
  (no 403 or 422 in the cloud log; one 401 at 21:38:26, after which the upload took a new
  token).
- Screen off (r3-off-2112): saved 21:29:55, screen off 21:29:56 (sleep button). The upload
  started on its 5-minute timer at 21:33:23 (cloud log: token, then the access log, history
  reads from 21:34:07), and the record was at the cloud at the 21:35:19 poll: 324 s after the
  save (arrivals.txt says 323: the script then timed from the sleep key; it now times from
  the save). Upload ticks in the cloud log: 21:33:23, 21:38:23, 21:43:23. The screen stayed off from the sleep
  key until 328.6 s later (dumpsys power mLastSleepTime/mLastWakeTime, power_after_run2.txt).
  The access log went through too (last_success 21:35:03). No refused write.
- Doze, try 1 (r3-doze-2140): unplugging the battery after the sleep key woke the screen
  and it stayed on (polls.tsv: Awake, IDLE at all 10 polls); not counted. A dumpsys power
  read at about 21:39, not saved to a file, gave mLastSleepTime 3974223447 and
  mLastWakeTime 3974223972 (525 ms apart). The script now unplugs first.
- Doze (r3-doze-2145): unplugged, screen off, `deviceidle force-idle`: Dozing and IDLE at
  every poll (15 of 15); saved 21:39:07, at the cloud at the 21:43:38 poll: 271 s after the
  save (arrivals.txt says 266, timed from after force-idle).
- Not tested: Doze the phone enters by itself after lying still (with its maintenance
  windows), and days without a network.
- Cleanup: the three test patients deleted on the phone (204; steps.tsv marks them FAIL
  because the script expected 200, now 204), receiver cleared, cloud stopped,
  battery reset, forwards removed.
