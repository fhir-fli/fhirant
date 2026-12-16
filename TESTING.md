# TESTING.md — FHIRant Test Inventory

## Summary

**1,487 tests** across 146 test files, all passing. Counted 2026-09-14 (server recounted 2026-09-22) by
running every package the way `.github/workflows/ci.yml` runs it, not from
memory (the 2026-08-30 figure was 936 across 69; before that a months-old 690
across 45 that listed the Flutter app not at all and gave `flutter test` for
packages that have no `flutter_test` dependency and cannot be run that way).

The tool is not a preference. A package whose pubspec has `sdk: flutter`
must use `flutter test`; the pure Dart ones must use `dart test`.

| Package | Tests | Files | Command |
|---------|-------|-------|---------|
| fhirant_server | 1,831 | 204 | `cd packages/fhirant_server && dart test` (recounted 2026-11-22) |
| fhirant_db | 160 | 11 | `cd packages/fhirant_db && dart test` (recounted 2026-11-22) |
| fhirant | 47 | 6 | `cd packages/fhirant && flutter test` (recounted 2026-11-22) |
| fhirant_secure_storage | 7 | 1 | `cd packages/fhirant_secure_storage && flutter test` |
| fhirant_logging | 8 | 1 | `cd packages/fhirant_logging && dart test` |

## Test Organization

### fhirant_server — Handler Tests (30 of the 39 files)

| File | Description |
|------|-------------|
| `test/handlers/auth_handler_test.dart` | Register + login flows |
| `test/handlers/authorize_handler_test.dart` | OAuth authorize endpoint |
| `test/handlers/refresh_handler_test.dart` | Token refresh |
| `test/handlers/revoke_handler_test.dart` | Token revocation |
| `test/handlers/resource_handler_test.dart` | GET resources / search |
| `test/handlers/get_resource_by_id_handler_test.dart` | GET by ID |
| `test/handlers/post_resource_handler_test.dart` | POST create |
| `test/handlers/put_resource_handler_test.dart` | PUT update |
| `test/handlers/patch_handler_test.dart` | PATCH (JSON Patch) |
| `test/handlers/bundle_handler_test.dart` | Transaction/batch bundles |
| `test/handlers/history_handler_test.dart` | History endpoints |
| `test/handlers/compartment_handler_test.dart` | Compartment search |
| `test/handlers/metadata_handler_test.dart` | CapabilityStatement |
| `test/handlers/metadata_definitions_test.dart` | REVIEW-2026-09-17 C3: every `operation.definition` the CapabilityStatement cites is an OperationDefinition the server holds after the shipped specification loads; the three compartments R4B defines no operation for cite this server's own (2) |
| `test/handlers/health_handler_test.dart` | Health check |
| `test/handlers/validate_handler_test.dart` | $validate |
| `test/handlers/terminology_handler_test.dart` | $validate-code, $lookup, $expand |
| `test/handlers/export_handler_test.dart` | Bulk export |
| `test/handlers/backup_handler_test.dart` | $backup / $restore |
| `test/handlers/fhirpath_handler_test.dart` | $fhirpath |
| `test/handlers/cql_handler_test.dart` | $cql / Library/$evaluate |
| `test/handlers/forecast_handler_test.dart` | $immds-forecast |
| `test/handlers/document_handler_test.dart` | $document |
| `test/handlers/meta_handler_test.dart` | $meta / $meta-add / $meta-delete |
| `test/handlers/elements_test.dart` | _elements and _summary response shaping, from the generated element metadata |
| `test/handlers/search_and_or_test.dart` | Repeated parameter = AND, comma = OR, through the REST path |
| `test/handlers/unsupported_modifier_test.dart` | A modifier the store does not support is a 400 |
| `test/handlers/search_refusal_test.dart` | The store's three refusals reach the client as 400 OperationOutcomes, at every entry point |
| `test/handlers/search_links_test.dart` | Self and paging links carry the parameters used; `_query` refused; `_count=0` |
| `test/handlers/restore_over_socket_test.dart` | `$backup` downloaded over a real socket restores into another server; a download the client drops leaves no copy (HIPAA R10) (3) |

### fhirant_server — Middleware Tests (5 files)

| File | Description |
|------|-------------|
| `test/middleware/auth_middleware_test.dart` | JWT validation, scope enforcement |
| `test/middleware/audit_middleware_test.dart` | AuditEvent creation |
| `test/middleware/audit_event_type_test.dart` | AuditEvent type, subtype and action per request, against IHE BALP, IUA ITI-71, DICOM PS3.15 and the R4B codes |
| `test/middleware/audit_queue_test.dart` | REVIEW-2026-09-17 A16: a batch the store refuses (false) or throws on is an error in the log file; a written batch logs nothing (3) |
| `test/middleware/cors_middleware_test.dart` | CORS headers |
| `test/middleware/content_negotiation_test.dart` | Accept/Content-Type handling |

### fhirant_server — Utility Tests (7 files)

| File | Description |
|------|-------------|
| `test/utils/search_parser_test.dart` | Search parameter parsing |
| `test/utils/smart_scopes_test.dart` | SMART scope parsing + enforcement |
| `test/utils/password_hasher_test.dart` | bcrypt hashing |
| `test/utils/password_policy_test.dart` | Password strength rules |
| `test/utils/json_patch_test.dart` | RFC 6902 arrays: `-` appends, add inserts and shifts, replace overwrites, move to `-` (6) |
| `test/utils/spec_loader_test.dart` | The specification loaded from an asset bundle in chunks, once (3) |
| `test/utils/backup_crypto_test.dart` | The passphrase envelope: round trip, nothing leaks, wrong passphrase and tampering refused, an iteration count above `maxKdfIterations` refused before deriving (REVIEW-2026-09-17 A16) (18) |
| `test/utils/pkce_test.dart` | REVIEW-2026-09-17 A16: S256 verifies RFC 7636 appendix B's pair; `plain` and unknown methods never verify (3) |

### fhirant_server — CLI Tests (1 file)

| File | What it covers |
|------|----------------|
| `test/cli/options_test.dart` | REVIEW-2026-09-17 S6: defaults; the `--config` YAML file sets what the command line did not and the command line wins; an unknown key, a non-map or unparsable file, a port outside 1–65535 and a non-positive retention are usage errors; S4: `--dev-mode` implies `--allow-public-key` and, with authentication on, the public key needs its own flag (13) |

### fhirant_server — Auth Tests (2 files)

| File | What it covers |
|------|----------------|
| `test/auth/admin_provisioning_test.dart` | The app's local first-administrator provisioning: created once, refused when one exists, username and password validated (6) |
| `test/auth/bootstrap_test.dart` | REVIEW-2026-09-17 A15: `FHIRANT_ADMIN_USERNAME`/`PASSWORD` seed the administrator (both or neither, policy applies, an existing administrator stands); a bootstrap token is issued fresh at every start and written owner-only while the store has no account, and removed once one exists; constant-time match (8) |

### fhirant_server — Service Tests (5 files)

| File | Description |
|------|-------------|
| `test/services/subscription_service_test.dart` | Criteria through the REST search, server-decided status, rest-hook delivery, failure policy, `end`; delivery from the queue after the write, deadline, order, back-pressure (30) |
| `test/services/websocket_subscriptions_test.dart` | `bind`/`ping` protocol and a websocket Subscription end to end (10) |
| `test/services/backup_service_test.dart` | Bundle-envelope backup and restore (10) |
| `test/services/backup_file_test.dart` | Encrypted SQLite backup file: create, restore, JSON detection, including a backup whose random salt starts with `{` and a JSON file cut mid-character; a restore over a newer local version is a new version with history kept (REVIEW-2026-09-17 D1); an unkeyed SQLite store refused as not encrypted (HIPAA R10) (15) |
| `test/services/hourly_cleanup_test.dart` | REVIEW-2026-09-17 S2: a cleanup step that throws is contained, the later steps still run, nothing reaches the timer's zone (2) |

### fhirant_server — Integration Tests (13 files)

| File | Description |
|------|-------------|
| `test/integration/crud_lifecycle_test.dart` | Full create/read/update/delete cycle |
| `test/integration/search_e2e_test.dart` | Search with real DB |
| `test/integration/has_search_e2e_test.dart` | _has reverse chaining |
| `test/integration/bundle_e2e_test.dart` | Transaction/batch with real DB |
| `test/integration/history_bundle_test.dart` | R4B http.html §3.1.0.11.4: one server's `_history` posted to another replays every version oldest first (create kept its id, two updates, a delete); one bad entry applies nothing; a `response.location` naming another resource, a missing request, a resource with no id and a DELETE with no id are refused; a history create entry carries its Location (5). Mutants: `tool/history_bundle_2026-11-19/mutants.tsv`, 6 of 6 caught |
| `test/integration/history_since_clock_test.dart` | R4B http.html §3.1.0.12 `_since` "at or after": a version at the instant is kept by system, type and instance history; a save after the clock is set back still reaches a `_since` reader (fhir_db 0.15.3 stamps). Both seen failing before the fix (2) |
| `test/integration/impossible_dates_refused_test.dart` | R4B profiles-types.json 4.3.0 date/dateTime "Dates SHALL be valid dates": POST and PUT refuse a birthDate that is not a real date (2025-13-45, 2025-02-30, 2025-1-01, junk after the day), an Observation refuses a cut-short offset, a forecast refuses a dose date; each 400 has a control with a real date that is stored or answered. fhir_r4 0.15.0 stored them cut short (4) |
| `test/integration/compartment_e2e_test.dart` | Compartment search with real DB |
| `test/integration/export_integration_test.dart` | Bulk export end-to-end |
| `test/integration/export_scale_test.dart` | REVIEW-2026-09-06 finding 34: export file is the stored JSON streamed with Content-Length, `Expires` = completion + retention, the sweep removes expired jobs and orphan directories, a job left running at restart is reported failed, an empty type leaves no output item (5) |
| `test/integration/auth_flow_test.dart` | Full auth lifecycle |
| `test/integration/dev_mode_test.dart` | Dev mode auth bypass |
| `test/integration/smart_scopes_e2e_test.dart` | SMART scope enforcement end-to-end |
| `test/integration/middleware_pipeline_test.dart` | Full middleware chain |
| `test/integration/include_e2e_test.dart` | `_include`/`_revinclude` by search parameter through the reference index; the page's include budget (`maxIncluded`) and its outcome entry |
| `test/integration/system_search_e2e_test.dart` | The all-types search: common-parameter rule, one page across types |
| `test/integration/authorization_review_test.dart` | REVIEW-2026-09-06 §1: scope grant, refresh tokens, compartments, lockout, PKCE, pipeline order (19) |
| `test/integration/authorization_review_2026_09_08_test.dart` | REVIEW-2026-09-08 §1: the root path, Bundle entries, per-type compartment, history, system search, `$document`, `$evaluate`, conditional create/delete, includes, write bodies, export ownership, account re-read, authorize redirect, dev-mode registration (36) |
| `test/integration/wrong_answers_review_2026_09_08_test.dart` | REVIEW-2026-09-08 §2: POST ignores the client id, If-Match on PATCH and Bundle entries, JSON Patch replace, Bundle entry searches and conditional deletes, transaction processing order (2026-09-06 row 16), history paging links, versioned Location, OperationOutcome 404s, SUBSETTED as a tag, `$export` parameter refusal (22) |
| `test/integration/custom_search_parameter_test.dart` | Uploaded SearchParameters (US Core `race`): indexed and searchable, listed in the CapabilityStatement, `$reindex` for earlier resources, 400 for one the store cannot index by (also as a Bundle entry), admin-only create and delete (5) |
| `test/integration/store_review_2026_09_08_test.dart` | REVIEW-2026-09-08 rows 35, 36, 42: restore merges accounts by username, the tombstone is a history column, the envelope check reads the file's head (5) |
| `test/integration/backup_file_e2e_test.dart` | `$backup` as an encrypted SQLite file, streamed; `$restore` of that file or the envelope; no copy left behind when the download is read, broken off or never read, or the backup fails partway; the hourly sweep and its in-use guard; an unkeyed SQLite store refused over HTTP (HIPAA R10) (11) |
| `test/integration/integrity_review_test.dart` | REVIEW-2026-09-06 §3 at the HTTP surface: If-Match inside the write, stored resource returned, deleted-resource history and 410, meta kept on update, history paged in SQL (11) |
| `test/integration/hygiene_review_test.dart` | REVIEW-2026-09-06 §2 rows 21, 23, 24, 26 at the HTTP surface: `-` append through PATCH, Parameters patch 415 alone and in a Bundle, unsupported ValueSet compose refused by `$expand`, `$validate-code` and `:in`, `exclude.concept` honoured, unknown parameter ignored, a value ending in `:missing` is a value (9) |
| `test/integration/scale_review_test.dart` | REVIEW-2026-09-06 §5 at the HTTP surface: `_count` refused below zero and capped at 500 with the client's value in the self link, `$everything` paged before hydrating with links, conditional delete bounded at 100 and transactional (7) |
| `test/integration/base_url_test.dart` | `FhirAntServer.baseUrl` reaches the store; absolute references under it match |
| `test/integration/encounter_date_e2e_test.dart` | A Period-valued date parameter through the REST path |
| `test/integration/read_outside_compartment_test.dart` | REVIEW-2026-09-17 A13: for a patient token, a read, vread, history, `$meta`, `$document`, `$everything`, compartment search and Bundle GET entry of another patient's resource (or a deleted one) is the route's absent answer, id for id; writes stay 403 (3) |
| `test/integration/authorization_code_single_use_test.dart` | REVIEW-2026-09-17 A16: two concurrent exchanges of one authorization code give exactly one 200; a reuse is 400 and ends the tokens from the first exchange (RFC 6749 §4.1.2) (2) |
| `test/integration/no_store_test.dart` | REVIEW-2026-09-17 A16: `Cache-Control: no-store` and `Pragma: no-cache` on login, first registration, both token grants, the password change, the JSON authorize response and the code redirect (RFC 6749 §5.1) (7) |
| `test/integration/login_page_headers_test.dart` | REVIEW-2026-09-17 A16: the login form, the form after a wrong password, and an authorization error page carry `X-Frame-Options: DENY`, the CSP with `frame-ancestors 'none'` and `form-action 'self'`, `nosniff` and `no-store` (3) |
| `test/integration/refresh_reuse_test.dart` | REVIEW-2026-09-17 A16: a rotated-away refresh token presented again ends the active refresh token and the access token with it (RFC 9700 §4.14.2); a forged token in the revoked table ends nothing (2) |
| `test/integration/failed_login_audit_test.dart` | REVIEW-2026-09-17 A16: a refused login is an AuditEvent naming the account that was tried (`agent.name`, `who.display`, no identifier, outcome 4); a bare unauthenticated read is still not recorded (3) |
| `test/integration/audit_retention_test.dart` | REVIEW-2026-09-17 A16: the hourly sweep removes AuditEvents older than `auditRetention` with their history and index rows; the default is six years (45 CFR 164.316(b)(2)(i)) (2) |
| `test/integration/every_route_is_guarded_test.dart` | Every route the server registers, read from its own registrations (91, of which 51 are operations): none answers without a token, and none returns data to a token whose scopes cover nothing it serves (3) |
| `test/integration/every_route_is_audited_test.dart` | Every registered route that touches the record leaves an AuditEvent, called with an admin token; the six public routes are skipped with their reasons (1) |
| `test/integration/every_route_fails_with_an_outcome_test.dart` | Every registered FHIR route, sent a request that cannot succeed, fails with an OperationOutcome (R4B http.html SHOULD); an unmatched path's plain-text 404 is permitted and not covered (1) |
| `test/integration/every_route_is_rate_limited_test.dart` | Every registered route, plus a path no route matches and a method none registers, is refused (429) once the bucket is spent; each route floods its own server because at handler level all requests share one bucket; the credential endpoints have their own tighter bucket, with a general-bucket route as control; the route list's own count (91, of which 51 operations) is asserted (5) |
| `test/integration/store_failure_carries_cause_test.dart` | A save on a closed store logs a SEVERE record carrying the exception and answers 500 with an OperationOutcome; the wrapper used to swallow the cause and the create handler answered 400 (1) |
| `test/integration/every_route_refuses_a_garbled_body_test.dart` | Every registered route that reads a body, sent `{this is not json` under two content types, answers 4xx, never 5xx (RFC 9110 §15.5.1); register and login answered 500 before (1) |
| `test/integration/every_route_answers_an_absent_id_alike_test.dart` | Every registered route that names a resource id (24, PUT excluded), sent an absent id, answers 404, `application/fhir+json`, OperationOutcome issue code `not-found`; DELETE carried `exception` before the shared lookup (1) |
| `test/integration/every_session_carries_the_account_test.dart` | Register, login, the refresh grant and the caller's password change each mint tokens carrying the account row's current generation, id and held scopes, across a role change that moves the generation on; fails at login when the shared minter is given generation 0 (1) |
| `test/integration/every_search_route_pages_alike_test.dart` | The four paged routes (type, system and compartment search, $everything), each with three matches and asked for the middle one, answer the same link set (self, first, previous, next, last), drop an unknown parameter from the self link, and honour `_total=none`; $everything failed all three before the shared page builder (2) |
| `test/integration/every_canonical_lookup_honours_version_test.dart` | Two versions of one ValueSet and one CodeSystem held: `$expand?url=X|2` expands version 2, `$lookup?system=X|1` reads version 1, and `url|3` answers 404; passed before the shared finder and pins what it keeps (3) |
| `test/integration/a_degraded_health_check_logs_why_test.dart` | A health check whose store probe fails answers `degraded` and logs a warning carrying the exception; it logged nothing before (1) |
| `test/integration/every_search_route_honours_prefer_handling_test.dart` | The type, system and compartment searches each refuse an unknown parameter and an unknown `_sort` rule under `Prefer: handling=strict` (400) and drop it under lenient or no header (200); before, the compartment search ignored the header and the system search refused under lenient (4) |
| `test/integration/refusals_are_audited_test.dart` | A refused request is still audited: a garbled token (as anonymous), a deactivated account, a token older than an account change, and a valid token without the scope each leave one failure record naming whoever the token proved; no credential leaves none; allowed and dev-mode requests are controls (7) |
| `test/integration/bootstrap_token_test.dart` | REVIEW-2026-09-17 A15: with a bootstrap token issued, `/auth/status` says so, the first registration without it or with a wrong one is 403, the header or the body field creates the administrator, afterwards the token opens nothing, and a server with no token leaves the first registration open (7) |
| `test/integration/account_management_test.dart` | REVIEW-2026-09-17 A14: own password change (wrong current 401, policy 400, old access and refresh tokens 401 after, new pair works), admin reset, deactivate/activate, role and scopes changes each end the old sessions, list carries no secrets, last-admin guard 409, non-admin 403, unknown id 404, a token behind the account's generation 401 (10) |
| `test/integration/login_answers_alike_test.dart` | REVIEW-2026-09-17 A12: a wrong password, an unknown account, a deactivated one and a locked one get the same 401 and body from `/auth/login` and `/auth/authorize`; the right password still logs in (3) |
| `test/integration/translate_test.dart` | REVIEW-2026-09-17 C7: `$translate` returns every target across matching groups as `match` parts with equivalence, concept, product and source; `result` false for an unmatched target or an unknown code (3) |
| `test/integration/put_id_grammar_test.dart` | REVIEW-2026-09-17 C5: `PUT /[type]/[id]` refuses an id outside R4B's `id` regex and creates under one inside it (2) |
| `test/integration/conditional_update_test.dart` | REVIEW-2026-09-17 C2: `PUT /[type]?criteria` by the five rows of R4B http.html 3.1.0.4.3 (create, update-as-create, update the match, 400 on a different id, 412 on several), no criteria 400, criteria searched as a search, inside a transaction, inside a patient compartment (10) |
| `test/integration/bundle_entry_url_test.dart` | REVIEW-2026-09-17 Q7: an entry URL with a third segment or a non-id second segment (`_history`, `$everything`, `$validate`) is a 400 on that entry, not the first two segments (1) |
| `test/integration/bundle_entry_search_test.dart` | REVIEW-2026-09-17 Q6: eight search URLs (`_has`, `_include`, `_revinclude`, `_summary=count`, `_elements`, `_filter`, `_total=none`, plain) as batch entries and as REST requests must agree; `Prefer: handling=strict` reaches the entry (3) |
| `test/integration/program_sandbox_test.dart` | REVIEW-2026-09-17 A9: `$fhirpath`, `$cql` and `$transform` past the deadline are 422 `too-costly` and the server answers the next request; `runProgram` value, kill at deadline, program error; `runHostedProgram` host answers, host failure, `HostResourceCache` round trip (11) |
| `test/integration/history_paging_test.dart` | Type and system history: following `next` links (which carry `_cursor`, not `_offset`) returns every version once in the unpaged order, the total on the first page only; a cursor the server could not have given, or one with `_offset`, `_at` or given twice, is 400 (4) |
| `test/integration/server_sync_test.dart` | `$sync` between two servers, this one the lower side and the peer the level above, over a real socket: records new on either side reach the other with ids kept and `meta.source` neither added nor changed; a first sync is one `$sync-up` and one `$sync-down`, and the next sends nothing up; records new after a first sync go in one call each way; one record the level above refuses holds back only itself; a record the level above could not settle (412) moves no cursor and goes up next run; a side read whole after its clock went back sends nothing; more than 500 records take two calls up; writes past this server's storage floor are refused; a record this store lost is brought back; a second sync writes nothing; different fields both kept; the same field takes the later save, both ways, as a clash; every version saved here is in the peer's history; delete against edit both ways; AuditEvents not synced; the specification each server loads is neither copied nor settled, and an administrator's edit is (7); a peer gone after the upload moves no cursor and nothing goes up twice; an upload refused whole is a failure for each record; records this side refuses together are written one by one; a change at the peer before the upload or before the download is settled in the same run; both sides deleted is no failure; versions that reached the peer in a run that then failed here are not sent again; every version goes up oldest first in one call; a sync started from the peer's side agrees; admin only; non-http peer 400; peer token used, missing token reported; a peer key that is not a resource stops the sync; a read-only caller writes nothing here; `$sync-up` from a read-only caller refuses each record and writes nothing; writes here audited as the caller's; credentials in the peer URL 400; plain http 400; history taken in the server's order; a clock set back is read whole; the rule decides with field times (49)
| `test/sync/decide_test.dart` | The rule the level above settles with (`decide.dart`), times set by the test: field by field for Patient (a field changed only below taken, both sides' different fields kept, the later save of the same field wins either way, an equal time keeps the value above, a removal, a version that changed nothing writes nothing); whole for MedicationRequest, never a mix, and the loser into history first; deletes against edits both ways, a delete of what is not held; a new record; a record of its id alone, new, made again after a delete either side of it, already held; a clock more than 5 minutes ahead wins no clash but still reaches a store without the record; field times from versions without a row and a row believed only for its content (24) |
| `test/integration/sync_chain_test.dart` | A cloud server, a ground server and two phones, each over TLS, each phone syncing as one approved person on it: a record reaches everywhere; different fields on two phones and the cloud all kept; the same field on a phone and the cloud, each order, the later save everywhere and the other in the history; the same field on two phones; a field the cloud settled carries its time to the ground; an order is never mixed; delete later wins, edit later wins; the cloud out of reach and back; a phone saving during its own sync loses nothing; a record saved again unchanged during a sync still gets the change made above; a second sync writes nothing at any level; no record carries sync bookkeeping (14). Mutants for all four sync files: `tool/sync_2026-12-15/mutants.txt`, 13 of 14 caught (the one missed is the upload's one-Bundle speed choice), run before phones synced as people; the person sync has its own: `tool/sync_2026-12-16/mutants.txt`
| `test/integration/person_sign_in_test.dart` | A phone signs a person in at the main server (RFC 7523 jwt-bearer, `auth/person_grant.dart`): the first ask waits for approval; once approved a five-minute token, no refresh token, naming the phone; the person's saves are recorded as theirs; refused, switched off or the phone removed, no token; an assertion with a sub that is not a person id or is the phone, no name, or another server's audience is refused, as are an unregistered key, an app that is not a phone, and a replayed assertion; only an administrator lists, approves or refuses; an unknown role and a person no phone asked for are refused |
| `test/integration/main_server_sync_test.dart` | Phones syncing as the people on them with the main server, over TLS: each version goes up as the person who saved it; a person not approved, a save with no recorded saver, and a role that may not write each wait on the phone and say why, and nothing later in that record goes up before them; nobody approved stops at the sign-in; records come down as the first person who may read them all, and with nobody who may, the sync says so; a record held back and then out of reach once approved stays on the list and goes up later; a record deleted above before the phone held it, then made on the phone by a person who waits, goes up once they are approved; a sync stopped right after writing a record taken down loses nothing (the pair is in the record's commit); a record pointing at one that waits goes up on its own; the phone's own token cannot `$sync-up` or `$sync-down` a record the main server holds (403); a removed phone syncs as nobody; plus the clash cases between two phones. Mutants: `tool/sync_2026-12-16/mutants.txt` |
| `test/integration/restore_people_test.dart` | A restore without the server state brings no phone approval, saver or waiting list with the records; with it, all three; a backup's account for a person who has one here is left out and the restore goes on; a backup's approved person whose account is left out (its name taken here) is asked about again (4; here because this package's build has the cipher) |
| `test/integration/device_join_test.dart` | One QR scan registers the phone for its access log alone; once a person on it is approved it syncs as them |

### fhirant_db — Unit Tests (18 files; the main ones below)

| File | Description |
|------|-------------|
| `test/unit/fhirant_db_test.dart` | CRUD operations |
| `test/unit/history_test.dart` | Version history; a new store pages history with the history order indexes; versions sharing a millisecond and a version id paged in one total order, by offset and by position; a position pages with `_since`, not with `_at` or an offset |
| `test/unit/search_test.dart` | Search parameter indexing + querying |
| `test/unit/account_owner_claim_test.dart` | An account waiting for its owner: the held password, the code, the wait running out |
| `test/unit/backup_file_test.dart` | `copyEncrypted`/`restoreEncrypted` refuse a build without the cipher (3) |
| `test/unit/export_stream_test.dart` | `exportJson` streams the stored JSON by rowid keyset, `since` and `ids` chunks; finished-job and stale-job queries for the export sweep (7) |
| `test/unit/people_on_phones_test.dart` | Schema 42: a person's first ask from a phone waits, asking again changes only the name; approval makes the account (username the name, a number added on a clash or a short name); a refused person stays refused; approval with no ask is refused; a save, a list save and a delete inside a `savedByZoneKey` zone record the person, outside it nobody, a failed save nobody; held-back records kept per peer and replaced whole (12) |
| `test/unit/sync_tables_test.dart` | Schema 29: a schema-28 store gains `sync_peers`/`sync_pairs`; cursors and pairs kept per peer; many pairs read in one query; both are server state. Schema 41: `sync_times` per version, read by key, replaced, 900 keys in one read; neither device-only nor server state; the newest version id counts a delete (7) |

## Running Tests

```bash
# All server tests
cd packages/fhirant_server && flutter test

# All database tests
cd packages/fhirant_db && flutter test

# Single test file
cd packages/fhirant_server && flutter test test/handlers/auth_handler_test.dart

# With verbose output
cd packages/fhirant_server && flutter test --reporter expanded

# With coverage
cd packages/fhirant_server && flutter test --coverage
```

## Test Infrastructure

- **Framework**: `flutter_test` (required because `fhirant_db` has Flutter dependencies)
- **Mocking**: `mocktail` — `FhirAntDb` is mocked in all server handler tests
- **Integration tests**: use real in-memory `FhirAntDb` instances (no SQLCipher, no encryption)
- **DB tests**: require sqlite3 native library installed on the system

## Coverage Gaps

- **fhirant_secure_storage** — 0 tests. Wraps `flutter_secure_storage`; needs mock-based unit tests.
- **fhirant_logging** — 0 tests. Simple singleton; needs basic smoke tests.
- **Coverage reporting** — not yet configured in CI.
- **Conformance suite** — no automated FHIR conformance/Touchstone testing.
