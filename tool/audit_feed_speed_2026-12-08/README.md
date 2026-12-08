# How long this server takes to validate one AuditEvent (2026-12-08)

`packages/fhirant_server/tool/audit_feed_speed.dart`, run from `packages/fhirant_server`:

    dart run tool/audit_feed_speed.dart ../../tool/audit_feed_speed_2026-12-08/result-full.txt 1 full
    dart run tool/audit_feed_speed.dart ../../tool/audit_feed_speed_2026-12-08/result-partial.txt 3 partial
    dart run tool/audit_feed_speed.dart ../../tool/audit_feed_speed_2026-12-08/result-partial-memo.txt 3 partial memo

fhir_validation 0.13.3, fhir_path 0.15.x as locked on main 29656c3. One scarab-shaped sign-in event.

| Store holds | Per record | getStructureDefinitions |
|---|---|---|
| whole shipped spec (a real server) | 1,124 s (18.7 min) | 80 calls, 14.0 s each |
| data types + AuditEvent + value sets (the test's set) | 77-86 s | 80 calls, ~0.9 s each |
| same, list kept for the one validation (`memo`) | 2.4-4.5 s | read once |
| whole shipped spec, with the fix (result-full-fixed.txt) | first 10.5 s, then 0.88-0.96 s | read once per store, kept |

Every FHIRPath invariant the validator runs asks the store for every
StructureDefinition (fhir_path `fhir_worker_context.dart` line 56), and
`DbResourceCache.getStructureDefinitions` reads and parses all of them each time.

Memory for one held copy (`packages/fhirant_server/tool/sd_memory.dart`, result-sd-memory.txt):
918 StructureDefinitions, 39 MB of JSON, decoded and held: resident size rose 86 MB (a second
run: 104 MB). Measured on this laptop's Dart VM, not on a phone.

The fix (`DbResourceCache`, `_DecodedDefinitions`): one decoded list per store, read again
only when fhirant_db's `definition_generation` count (schema 38, moved by triggers on every
write of a StructureDefinition) has changed.
