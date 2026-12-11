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
  resources every fhirant loads, tagged spec). The cloud refused 844 writes (423 POST, 421
  PUT SearchParameter, 403: a device may not write a SearchParameter) and took 265, which
  overwrote its CodeSystems. The upload was still going at 19:44:50 with 1,535 access-log
  records waiting. Fix: sync leaves spec-tagged resources alone, as $export and $backup do
  (branch sync-skips-spec).
- FOUND (laptop setup, not the product): the cloud had no specification loaded (--spec-path
  missing, default /app/fhir_spec is the Docker path), so it refused the phone's access log:
  422 "No StructureDefinition found for resourceType: AuditEvent". Script now passes it.
- Stopped 19:45: receiver cleared on the phone, cloud stopped. Next: install the fixed build,
  then screen-off and Doze runs with a new patient id each.
