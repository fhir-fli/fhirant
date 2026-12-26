# CLAUDE.md

> **Universal rules are in `~/.claude/CLAUDE.md`** — it loads in every session, in
> every directory, so they are not repeated here. Full records: `~/.claude/rule-records/`.
> This file holds project facts only.

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Key Documents

- **SPEC.md** — Feature specifications, architecture, and Given/When/Then scenarios
- **PLAN.md** — Remaining work with checkboxes (update after completing each step)
- **TESTING.md** — Test inventory, running instructions, and coverage gaps

## Repository Overview

FHIRant (Fast Healthcare Interoperability Resources Agile Networking Tool) is a FHIR R4 server built with Dart. It runs standalone as a CLI process or embedded in the Flutter mobile app. It lives alongside the larger `fhir/` family and depends on its packages from pub.dev (`fhir_r4`, `fhir_r4_bulk`, `fhir_r4_path`, `fhir_r4_mapping`, `fhir_r4_validation`, `fhir_r4_cql` at ^0.16.0, `fhir_db` ^0.16.6 (with `fhir_r4_db` ^0.16.0), `fhir_node` ^0.6.1, `cql` ^0.8.0; fhir_r4 0.16.0 refuses a date that is not a real date instead of cutting it short). There are no `dependency_overrides` in the committed pubspecs; to work against an unreleased checkout, put a gitignored `pubspec_overrides.yaml` in the package. The path dependencies are the internal `fhirant_*` packages; `cicada` is a git dependency at `main`.

## Package Structure

```
fhirant/
└── packages/
    ├── fhirant/               # Flutter mobile app (dashboard, resource browser)
    ├── fhirant_server/        # Shelf-based HTTP server, routing, handlers
    ├── fhirant_db/            # Drift/SQLite database with search indexing
    ├── fhirant_logging/       # Singleton JSON logging service
    ├── fhirant_secure_storage/  # Encrypted credential/key storage
    └── fhirant_crypto/        # Rust crate (rust/) + dart:ffi bindings: the TLS certificate, Argon2id, AES-256-GCM
```

**Dependency graph:** `fhirant (Flutter app) → fhirant_server → fhirant_db → fhirant_secure_storage → fhirant_crypto, fhirant_logging`; fhirant_server also depends on fhirant_crypto directly

**Building needs Rust.** fhirant_crypto's build hook (`hook/build.dart`, `native_toolchain_rust`) runs `rustup` and builds `rust/` for each target; `rust/rust-toolchain.toml` fixes the version (1.100.1) and targets, which rustup downloads on first use. `rustup` must be on the PATH (installed here 2026-12-01 with `--no-modify-path`: `~/.cargo/bin`). GitHub's ubuntu runners have rustup. Since 2026-12-03 the server depends on it too (password hashes, backup and export encryption), so the Dockerfile's build stage installs rustup and `dart build cli` bundles `libfhirant_crypto.so` beside `libsqlite3mc.so`.

## How changes land

`main` is protected (set 2026-09-22): direct pushes are refused, and a merge
needs the `build` and `docker` CI checks green, admins included. Every
change goes on its own short-lived branch, as one pull request, merged
by `gh pr merge --auto --squash` when CI passes. One change per pull
request, merged the same day; no standing dev branch (DORA,
trunk-based development). The strict analyzer flags are on in the root
`analysis_options.yaml`.

## Common Commands

```bash
# Install dependencies (no melos — each package resolves on its own)
for p in packages/*/; do (cd "$p" && flutter pub get); done

# The server serves TLS or does not start (HIPAA R16): --https with a
# certificate and key, or --trusted-proxy naming the reverse proxy that ends
# TLS in front of it (docker-compose.yml). A self-signed pair for testing:
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout key.pem -out cert.pem -days 30 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost

# Run the server with authentication (FHIRANT_ENCRYPTION_KEY required; the
# first administrator comes from FHIRANT_ADMIN_USERNAME/PASSWORD or the
# one-time bootstrap token the server logs)
FHIRANT_ENCRYPTION_KEY=... dart run packages/fhirant_server/bin/server.dart --port 8080 --db-path data/db --https --cert-path cert.pem --key-path key.pem

# Run the server in dev mode: no authentication, and the public default key
# is allowed (--dev-mode implies --allow-public-key; it does not allow plain HTTP)
dart run packages/fhirant_server/bin/server.dart --dev-mode --port 8080 --db-path data/db --https --cert-path cert.pem --key-path key.pem

# Run all server tests (pure Dart: `dart test`, not `flutter test`)
cd packages/fhirant_server && dart test

# Run all database tests
cd packages/fhirant_db && dart test

# Run a specific test file
cd packages/fhirant_server && dart test test/utils/search_parser_test.dart

# Analyze a package
dart analyze packages/fhirant_server

# Format a package
dart format packages/fhirant_server

# There is no Drift code generation in fhirant_db: its tables are the
# fhir_db core's plus hand-written customStatement DDL (fhirant_db.dart).
```

## Critical File Access Rules

**NEVER recursively read:**
- `packages/fhirant_server/assets/fhir_spec/` — FHIR specification files
- `packages/fhirant_server/assets/mimic/` — MIMIC-IV test data

**Where the search machinery actually lives (consolidated out of fhirant):**
- `FhirAntDb` (`packages/fhirant_db/lib/db/fhirant_db.dart`) **extends `FhirDb` from the published `fhir_r4_db` package** and inherits all search/index/CRUD/history from it. fhirant_db no longer contains the big generated search file or its own Drift `.g.dart`.
- The generated search-parameter extraction (~27k lines) + the 9 Drift search tables live in **`fhir_r4/packages/fhir_r4_db/lib/src/search/search_parameters.dart`** and `.../src/tables/*_search_table.dart`, produced by **`fhir_generator/lib/src/generate_db_search_parameters.dart`** (+ `parse_search_parameters.dart`). Do not hand-edit; regenerate via the generator.
- What remains in fhirant is hand-written: `fhirant_server/lib/src/utils/search_param_definitions.dart` (CapabilityStatement search-param declarations) and `search_parser.dart` (parses incoming query strings).

**Safe to read:**
- `lib/src/**/*.dart` source files in any package
- `test/**_test.dart` test files
- `pubspec.yaml`, `analysis_options.yaml`

## Architecture

### Server Layer (`fhirant_server`)

Shelf + shelf_router HTTP server. The main class `FhirAntServer` (in `lib/src/fhirant_server.dart`) builds a router with 75+ route registrations.

#### Middleware Pipeline

Requests pass through middleware in this order:

1. **Trusted client IP** — overwrites `X-Forwarded-For` with the socket address, or, when the socket is a `--trusted-proxy` (Caddy in docker-compose.yml), with the address that proxy forwarded (`middlewares/client_address.dart`: MDN's trusted-proxy list, ASVS 5.0.0 V15.3.4). None named by default; phones and the main server name none
   **HSTS**: a response that went out over TLS (the server's own, or a trusted proxy's `X-Forwarded-Proto: https`) carries `Strict-Transport-Security: max-age=63072000; includeSubDomains` (OWASP HTTP Headers Cheat Sheet, less `preload`; RFC 6797 §7.2: never over plain HTTP; `middlewares/hsts_middleware.dart`)
2. **Logging** — logs method, path shape, status, duration, client IP; emits to `requestLog` stream
3. **CORS** — cross-origin headers only when an origin is configured
4. **Rate limiting (general)** — before auth and audit, so a flood is counted before it costs anything (default 600 per 60 s per address)
5. **Body limit** — a body over `maxRequestBody` (default 16 MiB) is 413 before it is read; `$restore` streams to disk and is exempt
6. **Content Negotiation** — validates Accept/Content-Type headers
7. **Rate limiting (credentials)** — `/auth/login`, `/auth/authorize`, `/auth/token`, `/auth/register`, `/auth/claim` only (default 10 per 60 s; `/auth/password` needs a token and is not in this bucket)
8. **Audit** — writes AuditEvent resources to DB; outside the auth check so a refused token, deactivated account or missing scope is recorded, with the agent the auth check names on the response (`audit_agent`); a request that presented no credential and got 401 is not recorded
9. **Auth** — JWT validation (refresh tokens refused) + SMART scope enforcement (or dev-mode bypass injecting synthetic admin)
10. **Router** — dispatches to handler

#### Route Table

What each route asks a caller for (SMART permission, resource type, special rule) is pinned per route in `packages/fhirant_server/test/auth/route_scope_table_test.dart`, read against the router's own registrations.

| Domain | Route Pattern | Handler | Purpose |
|--------|---|---|---|
| **Auth** | `GET /auth/status` | `authStatusHandler` | `firstUser`, and whether the first registration needs the bootstrap token |
| | `POST /auth/register` | `registerHandler` | Create user account (the first one, with no account in the store, must carry the CLI's bootstrap token and chooses its own password; after that, admin only, no password in the body; the account waits for its owner (`/auth/claim`), and the reply carries no secret and no session) |
| | `POST /auth/login` | `loginHandler` | Authenticate, get JWT |
| | `POST /auth/token` | `refreshHandler` | Refresh access token |
| | `POST /auth/revoke` | `revokeHandler` | Revoke refresh token |
| | `POST /auth/logout` | `logoutHandler` | Log out |
| | `GET /auth/authorize` | `authorizeGetHandler` | OAuth authorize (GET) |
| | `POST /auth/authorize` | `authorizePostHandler` / `authorizeJsonHandler` | OAuth authorize (POST) |
| | `POST /auth/password` | `changePasswordHandler` | The caller changes its own password (current password checked; returns a fresh token pair) |
| | `POST /auth/claim` | `claimHandler` | No token. The owner of an account waiting for them sends `username` + `new_password`; the reply (202) carries a code to show the administrator. Same reply for an account that does not wait; credential rate limit |
| **Admin** | `POST /admin/unlock/<userId>` | `unlockAccountHandler` | Unlock locked account |
| | `GET /admin/users` | `listUsersHandler` | Every account, without secrets |
| | `POST /admin/users/<userId>/password` | `resetPasswordHandler` | Reset an account's password: no body; the old password and every session end, the account waits for its owner, the reply carries no secret |
| | `POST /admin/users/<userId>/approve` | `approveClaimHandler` | Approve the password the owner sent, by `code`; a wrong code drops it |
| | `POST /admin/users/<userId>/deactivate` · `/activate` | `setActiveHandler` | Switch an account off or on (the last active admin cannot be switched off: 409) |
| | `PUT /admin/users/<userId>/role` | `setRoleHandler` | Change the role (the last active admin cannot be demoted: 409) |
| | `PUT /admin/users/<userId>/scopes` | `setScopesHandler` | Change the granted scopes (array, or null for the role's defaults) |
| | `PUT /admin/users/<userId>/can-add-people` | `setCanAddPeopleHandler` | `can_add_people` true or false (schema 50): the account may create and change other people's Practitioner and PractitionerRole, as a phone's person who can add people does (Grey 2026-12-26); it gives no deleting (that stays with the scopes, and only the administrator's delete staff records); one Practitioner per person id, and its person id never changes. Only an administrator sets it; a phone's own mark is not taken. Sessions end |
| | `GET /admin/clients` | `listClientsHandler` | Every registered app, with its addresses |
| | `PUT /admin/clients/<clientId>` | `putClientHandler` | Register an app or change it: `name`, `redirect_uris` (the whole list; each must pass the authorize route's form check); an app that signs in as itself gives `jwks` or `jwks_uri` and `system_scopes`; `"device": true` marks a phone of this server (schema 35), which never has the server's own authority; `"audit_forwarder": true` (schema 39, admin only) lets the app send AuditEvents naming other devices but never this server: the ground server registered at the cloud server, passing its phones' access logs on (IHE RESTful ATNA Rev. 3.6 Audit Record Forwarder; `auth/audit_feed.dart`). The ground server's own forwarding sends every AuditEvent it holds once a phone is registered at it as a device (`sync/audit_forwarder.dart`, `FhirAntDb.hasRegisteredDevices`); a phone passes over another device's; 201 new, 200 changed |
| | `DELETE /admin/clients/<clientId>` | `deleteClientHandler` | Remove an app: its codes go, its sessions are refused (204) |
| **Public** | `GET /` | `baseHandler` | Server info |
| | `GET /favicon.ico` | `favicoHandler` | Favicon |
| | `GET /health` | `healthHandler` | Health check + uptime |
| | `GET /metadata` | `metadataHandler` | CapabilityStatement |
| | `GET /.well-known/smart-configuration` | `smartConfigHandler` | SMART config discovery |
| **CQL** | `POST /Library/<id>/$evaluate` | `libraryEvaluateHandler` | Evaluate CQL library by ID |
| | `POST /Library/$evaluate` | `libraryEvaluateByUrlHandler` | Evaluate CQL library by URL |
| | `POST /$cql` | `cqlHandler` | Ad-hoc CQL evaluation |
| **Validation** | `ALL /$validate` | `validateHandler` | Validate resource (system) |
| | `ALL /<type>/$validate` | `validateHandler` | Validate resource (typed) |
| **Terminology** | `GET\|POST /CodeSystem/<id>/$validate-code` | `validateCodeHandler` | Validate code in CodeSystem |
| | `GET\|POST /CodeSystem/$validate-code` | `validateCodeHandler` | Validate code (by params) |
| | `GET\|POST /ValueSet/<id>/$validate-code` | `validateCodeHandler` | Validate code in ValueSet |
| | `GET\|POST /ValueSet/$validate-code` | `validateCodeHandler` | Validate code (by params) |
| | `GET\|POST /CodeSystem/<id>/$lookup` | `lookupHandler` | Code lookup |
| | `GET\|POST /CodeSystem/$lookup` | `lookupHandler` | Code lookup (by params) |
| | `GET\|POST /ValueSet/<id>/$expand` | `expandHandler` | ValueSet expansion |
| | `GET\|POST /ValueSet/$expand` | `expandHandler` | ValueSet expansion (by params) |
| **Reindex** | `POST /$reindex` | `reindexKickoffHandler` | Rebuild the search index (admin; async, 202 + `Content-Location`) |
| | `GET /$reindex-status` | `reindexStatusHandler` | Poll the rebuild |
| **Sync** | `POST /$sync` | `syncKickoffHandler` | Sync with the server above this one, `peer` = its https base URL (plain http is 400, HIPAA R16), `token` = a bearer token for it (admin or `system/`; async, 202 + `Content-Location`) |
| | `GET /$sync-status` | `syncStatusHandler` | Poll the sync; 200 is a Parameters of counts, decided conflicts, retries, failures; 202 also for a sync another process on the device runs (the store's lease) |
| | `POST /$sync-up` | `syncUpHandler` (`sync/upper_side.dart`) | The level below sends every version saved since its last sync and, per record, the version above they build on (`base`); this server works out what each changed, settles each record and keeps the result, every version sent included; answers per record (status, version, `sentAs`, clashes). At most 500 records a call |
| | `POST /$sync-down` | `syncDownHandler` | The current record of each key asked for (at most 500), as the caller may read it; to a server asking a record's `history` from the version it holds through (`since`), every version after it (copies and deletes marked), so both servers keep every version; refused from a person's phone; a key never held is 404 |
| | `GET /admin/sync-peers` | `syncPeersHandler` | Every server a sync completed with, and when (admin) |
| **Search index** | `GET /admin/search-parameters` | `searchParametersHandler` | Every stored SearchParameter: `use` indexed / inactive (status not active) / rejected (with `reason`), its type, bases and expression, and the store's indexing record for its code (state waiting/running/done/failed, interrupted, times, records read, error); codes queued for a parameter no longer stored under `removed` (admin) |
| **Backup/Restore** | `POST /$backup` | `backupHandler` | Full database backup |
| | `POST /$restore` | `restoreHandler` | Restore from backup |
| **FHIRPath** | `GET\|POST /$fhirpath` | `fhirPathHandler` | Evaluate FHIRPath expressions |
| **Forecasting** | `POST /$immds-forecast` | `immdsForecastHandler` | Immunization forecast (CDC) |
| | `POST /$immds-forecast-who` | `immdsForecastWhoHandler` | Immunization forecast (WHO) |
| **Mapping** | `POST /$transform` | `mappingHandler` | FHIR Mapping Language transform |
| **Bulk Export** | `GET /$export` | `exportKickoffHandler` | System-level bulk export |
| | `GET /Group/<id>/$export` | `exportKickoffHandler` | Group-level bulk export |
| | `GET /Patient/$export` | `exportKickoffHandler` | Patient-level bulk export |
| | `GET /$export-poll-status/<jobId>` | `exportStatusHandler` | Check export status |
| | `DELETE /$export-poll-status/<jobId>` | `exportDeleteHandler` | Cancel/delete export |
| | `GET /$export-file/<jobId>/<fileName>` | `exportFileHandler` | Download export file |
| **Document** | `GET /Composition/<id>/$document` | `documentHandler` | Generate document Bundle |
| **Everything** | `GET /<type>/<id>/$everything` | `everythingHandler` | Patient/Encounter $everything |
| **Meta** | `GET /<type>/<id>/$meta` | `metaHandler` | Get resource meta |
| | `POST /<type>/<id>/$meta-add` | `metaAddHandler` | Add meta tags |
| | `POST /<type>/<id>/$meta-delete` | `metaDeleteHandler` | Remove meta tags |
| **History** | `GET /<type>/<id>/_history/<vid>` | `vreadResourceHandler` | Version read |
| | `GET /<type>/<id>/_history` | `resourceHistoryHandler` | Resource history |
| | `GET /<type>/_history` | `typeHistoryHandler` | Type-level history |
| | `GET /_history` | `systemHistoryHandler` | System-level history |
| **Compartment** | `GET /<type>/<id>/<resourceType>` | `compartmentSearchHandler` | Compartment search |
| **Search** | `POST /_search` | `postSystemSearchHandler` | System-level POST search |
| | `POST /<type>/_search` | `postSearchHandler` | Type-level POST search |
| **CRUD** | `POST /` | `bundleHandler` | Transaction, batch or history Bundle (a history Bundle replays every version, oldest first, all or nothing; a POST entry keeps `resource.id`; R4B http.html §3.1.0.11.4) |
| | `GET /<type>` | `getResourcesHandler` | Search resources |
| | `POST /<type>` | `postResourceHandler` | Create resource |
| | `GET /<type>/<id>` | `getResourceByIdHandler` | Read resource |
| | `PUT /<type>?<criteria>` | `conditionalUpdateHandler` | Conditional update (R4B http.html 3.1.0.4.3; also as a Bundle entry) |
| | `PUT /<type>/<id>` | `putResourceHandler` | Update resource |
| | `PATCH /<type>/<id>` | `patchResourceHandler` | JSON Patch |
| | `DELETE /<type>/<id>` | `deleteResourceHandler` | Delete resource |
| | `DELETE /<type>` | `conditionalDeleteHandler` | Conditional delete |

### Authentication & Authorization

- **OAuth 2.0** authorization code flow; PKCE S256 required (`plain` refused). **An app signs no one in until an administrator registers it** (OWASP ASVS 5.0.0 V10.4.1, "a client-specific allowlist of pre-registered URIs"; REVIEW-2026-10-17 M1, fixed 2026-11-22): its `client_id`, a name, and every `redirect_uri` it may be sent back to (`oauth_clients` + `oauth_client_redirects`, fhirant_db schema 32; the pins of schema 16-31 became registrations with their one address). An unregistered `client_id`, or an address not registered for it, is a 400 page with no redirect, before the sign-in form; loopback addresses keep a free port (RFC 8252 §7.3). Removing an app deletes its unused codes and refuses its sessions, access and refresh, from then on: a session carries the app's `client_id` (`auth/token_bound.dart` `tokenAppRemoved`). Registered on the phone (Administration, Apps) or by `/admin/clients`
- **Granted scope** = requested ∩ account's grant (`SmartScopeEnforcer.grantScopes`); `openid`/`fhirUser`/`launch/*` pass through the response and stay out of the token claim
- **Patient context** comes from the account (`users.patient_id`, admin-set at `/auth/register` with `patient`), never from the request. A read of a resource outside the compartment is answered as absent (404, byte for byte with the route's real 404; R4B security.html; REVIEW-2026-09-17 A13); a write outside it is 403
- **JWT tokens**: HS256, 8-hour access tokens, 7-day refresh tokens; a token without a numeric `exp` is refused (RFC 9068 §2.2; ASVS V9.2.1); every session is minted by `JwtService.issueSession(user, scopes:)` from the account row, and an account's held scopes come from `SmartScopeEnforcer.heldScopes(user)` (one decision each, 2026-09-22). A token names its account by `sub`, the account's random 128-bit key (`users.account_key`, fhirant_db schema 31, carried by a backup), and carries no id, name, role or patient: the auth middleware reads the role and patient from the account and narrows the token's scopes to what the account holds, on every request. An access token's header `typ` is `at+jwt` (RFC 9068 §4); `iss`/`aud` are the CLI's `--base-url` when given and then checked exactly, and are absent on the phone; `client_id` is written for an OAuth client's session only (2026-11-21, REVIEW-2026-10-17 ASVS V10.3.3)
- **SMART on FHIR scopes**: `patient/*.read`, `user/Observation.write`, `system/*.*`, etc.
- **A phone registered as a device** (`oauth_clients.device`, fhirant_db schema 35; role `device`, `auth_middleware.dart`): a phone that keeps the main server's records holds `system/AuditEvent.c` and `system/*.cruds` (`deviceRecordsScope`) and reads, writes and searches every record, but `isSystemAuthorized` is false for it, so `$backup`, `$restore`, `$export`, `$reindex`, `$sync`, SearchParameter writes and rest-hook Subscriptions are 403 (a `system/*` scope alone used to open them; OWASP ASVS 5.0.0 V8.2.1). Only the administrator grants `system/*.cruds`, by ticking "Keeps this server's records" on the Apps tab, and only for a server below this one (the ground server registered at the cloud server); a pasted registration asking for it grants nothing by itself (`device_authority_test.dart`). A phone that joins by QR code gets `system/AuditEvent.c` alone (`deviceJoinScopes`)
- **A phone syncs as the people on it** (`auth/person_grant.dart`, `sync/main_server_sync.dart` `startAsPeople`; Grey 2026-12-16, Simple.org's model): a person is made on the phone (a `urn:uuid` id, a name, a PIN). The phone asks the main server for a token for them at `/auth/token` with `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer` (RFC 7523 §2.1): an assertion signed by the phone's own key, `iss` the phone's client_id, `sub` the person's id, a `name` claim; the phone's own id is never a person. The first ask is recorded (`person_phones`, fhirant_db schema 42) and refused until an administrator approves that person on that phone (Accounts tab, "Waiting for approval"; `/admin/phone-people`); the first approval makes the person's account (`users.person_id`, unique) with the role chosen, its username the person's name, its password one nobody holds; the person sets one with a new-account code only to use this server's own screens. A refusal, a switched-off account or a removed phone ends it. The token lasts 5 minutes, no refresh token; each is asked for again with a fresh assertion. Every refusal of the assertion is `invalid_grant` (RFC 7523 §3.1; `invalid_client` is for an app's own sign-in). Every version saved on the phone records who saved it (`version_savers`, in the save's transaction, from the zone value `savedByZoneKey` the token's person sets) and goes up as that person; a version whose person cannot sign in waits on the phone (`sync_waiting`; the Sync tab lists them and why), and nothing after it in that record goes up before it; it stays on the list until its newest version has gone up, whatever else fails meanwhile. A record that points at one waiting goes up on its own: the main server holds the reference before the record (fhirant checks no reference on a write). A record taken down is written with its sync pair in one commit. `person_phones`, `version_savers` and `sync_waiting` are server state: a restore without it (authentication off) brings none of them; with it, an approval whose person's account was left out (its username taken here) goes back to waiting. Records come down as the first person on the phone who may read every record (system `_history` asks it); the level above records each version it keeps as saved by the token's person
- **Account lockout**: 5 failed attempts → 15-minute lockout of password login, counted by one credential check shared by login and both authorize handlers (`lib/src/auth/credential_check.dart`); a lock does not end live sessions (deactivation does). A wrong password, an unknown account, a deactivated one and a locked one all answer 401 "Invalid username or password", with the hash computed first (OWASP Authentication Cheat Sheet, "Authentication Responses"; REVIEW-2026-09-17 A12)
- **Breached passwords** (OWASP ASVS 5.0.0 V6.2.12; Grey 2026-11-21): every password set at the first registration, `/auth/password`, `/auth/claim`, the CLI's environment seed and the app's admin dialog goes through `PasswordPolicy.check`: the local rules (12-128 characters, 30,407 common passwords), then Have I Been Pwned's range API (`utils/breached_passwords.dart`), which receives only the first 5 hex characters of the password's SHA-1, with `Add-Padding`. No answer in 3 s (offline, the phone in the field) accepts what the local rules accept; a listed password is 400. `FhirAntServer.breachedPasswords` defaults to the lookup; every test server passes `breachedPasswords:` (`every_test_server_stays_offline_test.dart`). Nothing is downloaded: a local copy would serve only the offline case, and is not built
- **One authorization table**: `authorizeRequest` (`lib/src/auth/request_authorization.dart`) decides every REST request and every Bundle entry: scopes, patient context (fails closed at the root too), HEAD as GET, AuditEvent append-only to clients, SearchParameter delete by system authority
- **Token revocation**: explicit revoke + hourly cleanup of expired tokens
- **AuditEvent retention**: none by default. A deployment that sets `auditRetention` (CLI `--audit-retention-days`) has the hourly sweep remove older AuditEvents with their history and index rows, through fhir_db's `purgeResourcesLastUpdatedBefore`. No source sets a period for audit records (NIST SP 800-66r2 §5.3.2 leaves it to the risk assessment), so the server deletes nothing unless told (REVIEW-2026-09-17 A16)
- **A change to an account ends its earlier sessions**: a password change or reset, deactivation, a role change or a scopes change moves `users.token_generation` on; every access and refresh token carries the generation it was issued under (claim `gen`), and the auth middleware and the refresh grant refuse one that is behind the account's (`lib/src/auth/token_bound.dart`; OWASP Session Management Cheat Sheet, "Renew the Session ID After Any Privilege Level Change"; REVIEW-2026-09-17 A14)
- **First administrator of a headless server** (`lib/src/auth/bootstrap.dart`; REVIEW-2026-09-17 A15): `FHIRANT_ADMIN_USERNAME` + `FHIRANT_ADMIN_PASSWORD` seed it at start through `AdminProvisioning` (policy applies; one variable without the other or a weak password refuses to start; an existing administrator is left alone). Without them, and with no account in the store, the CLI generates a one-time token at every start, logs it, writes it owner-only to `<db-path>/.bootstrap_token`, and the first `POST /auth/register` must carry it (`X-Bootstrap-Token` header or `bootstrap_token` body field) or is 403. The app passes no token: it provisions locally before serving
- **Dev mode**: `devMode: true` bypasses auth, injects synthetic admin user
- **User roles**: admin, clinician, readonly

### FHIR Operations

All implemented operations:

- `$validate` — Resource validation (system-level and type-level)
- `$everything` — Patient/Encounter compartment export
- `$document` — Composition-based document Bundle generation
- `$meta` / `$meta-add` / `$meta-delete` — Meta tag management
- `$backup` / `$restore` — Full database backup and restore
- `$reindex` — Rebuild the whole search index (admin, asynchronous); an uploaded SearchParameter no longer needs it
- `$sync` — Sync with the server above: send up, it settles clashes, take down (admin, asynchronous); `$sync-up` and `$sync-down` are the level above's side
- `$fhirpath` — Server-side FHIRPath expression evaluation
- `$cql` — Clinical Quality Language evaluation
- `Library/$evaluate` — CQL library evaluation
- `$transform` — FHIR Mapping Language transformations
- `$immds-forecast` / `$immds-forecast-who` — Immunization forecasting (CDC/WHO schedules)
- `$export` — Async bulk data export (system/group/patient level, NDJSON)
- `$validate-code` — Terminology code validation (CodeSystem, ValueSet)
- `$lookup` — CodeSystem code lookup
- `$expand` — ValueSet expansion

A client's program (`$fhirpath`, `$cql`, `Library/$evaluate`, `$transform`) runs in a fresh worker isolate under `FhirAntServer.programDeadline` (default 10 s) via `utils/program_sandbox.dart`; past the deadline the isolate is killed and the request is 422 `too-costly`. The worker may capture only port-sendable values, and must be built in a function whose scope holds no database (a closure carries its whole scope's context). `$transform`'s worker resolves canonicals through `HostResourceCache`, which asks the server's isolate.

### Database Layer (`fhirant_db`)

Drift ORM over SQLite with SQLCipher encryption. The main database class is `FhirAntDb` (in `db/fhirant_db.dart`).

**Tables:** `resources` (current versions), `resources_history` (all versions), `users` (with `patient_id` and `token_generation`), `oauth_clients` and `oauth_client_redirects` (registered apps; schema 32; `device`, schema 35), `authorization_codes`, `revoked_tokens`, `export_jobs`, `spec_loads` (which specification files the loader has finished; schema 27), `sync_peers` and `sync_pairs` (`$sync` bookkeeping; schema 29), `sync_lease` (the one running sync on the device; schema 33; a restore skips it), `person_phones`, `version_savers` and `sync_waiting` (who a phone syncs as, who saved each version on a phone, and what waits for its person; schema 42; a main server or the cloud, `FhirAntDb.savesSaverInVersion` set where `bin/server.dart` and the app's `database_service.dart` open the store, writes no `version_savers` row: who saved each version is its own `local-saved-by` extension, written by `saveResource`/`saveResourceList`/`deleteResource` from `savedByZoneKey`, so a restore of the records alone keeps it (the encrypted file, and the JSON backup, which a server restores keeping each record's local-save extensions), and `versionSavers` reads it with SQLite's JSON functions; `saveResources`, the bulk load the access log, specification and sample data use, stamps nobody, as the access log's batch is flushed from whichever person's zone; Grey 2026-12-20), `device_invitations` (SHA-256 of one-time codes a phone registers itself with, 10 minutes each; schema 37; a restore skips it), `definition_generation` (a count triggers move on every write of a StructureDefinition, through any connection, a restore and a purge included; schema 38; a restore skips the row and its own writes move it: `DbResourceCache` keeps the store's StructureDefinitions decoded, about 90-100 MB for the whole specification, and reads them again only when it moved. Read on every ask, validating one AuditEvent took 18.7 minutes; kept, 0.9 s, `tool/audit_feed_speed_2026-12-08`), plus 9 search parameter tables (string, token, date, number, quantity, reference, uri, composite, special).

**Search flow:**
1. On resource save, `search_parameters.dart` extracts all searchable values and indexes them into the appropriate tables
2. On search, each parameter's declared type (from the published definitions, never guessed from the value) picks its table and condition builder
3. One SQL statement per search (fhir_db `_pagedIds`, since 2026-10-01): repeated parameters AND as nested `IN`/`EXISTS` parts, comma values OR on one table, chains and `_has` as correlated subqueries on the reference table, `_sort` as a LEFT JOIN, the page as `LIMIT`. There is no Dart set path
4. A modifier the builders give no meaning (`_id:not`, `subject:Foo`) is refused with `UnsupportedSearchModifier` (R4B 3.1.1.4.4), never answered as something else
5. An uploaded `SearchParameter` (admin-only; `status: active`) is indexed by evaluating its FHIRPath expression on every later save of its base types (fhir_db `CustomSearchParameters`); what was stored before it is indexed by the store itself, in the background, after every save, delete or purge of a `SearchParameter` (fhir_db 0.15.7 `reindexOnSearchParameterChange`, on by default as HAPI FHIR's is; progress in `db.searchParameterIndexing.status()`, kept in the store file since fhir_db 0.16 so every connection reads it and a run cut off with its process is finished by the next; its lease table is device-only on restore); `POST /$reindex` rebuilds the whole index; the CapabilityStatement lists it. Every connection to the store file sees a change made through another (fhir_db 0.15.8): the phone's foreground service and its screens each open their own (`fhirant_db/test/unit/search_parameter_two_connections_test.dart`)
6. `identifier:of-type` searches its own `<param>:of-type` token rows (one per `Identifier.type.coding`)

### Secure Storage (`fhirant_secure_storage`)

Wraps `flutter_secure_storage` for encryption keys, the TLS identity, and passkeys; generates 256-bit encryption keys. The TLS identity comes from fhirant_crypto (rcgen, Rust): ECDSA P-256, self-signed, CN and DNS name `localhost`, ten years, keyUsage digitalSignature, serverAuth. Until 2026-11-30 it came from basic_utils 5.8.2, whose key usage BIT STRING (`03 03 01 A0 01`, an unused bit set, X.690 11.2.1) a Dart client refuses with `CANNOT_PARSE_LEAF_CERT`; `loadOrCreateTlsIdentity` replaces such a stored certificate once (`keyUsageEncoding`), so that phone's fingerprint changes.

### Logging (`fhirant_logging`)

Singleton `FhirantLogging()` that writes JSON-formatted logs to console and optional file. Levels: INFO, WARNING, ERROR.

### Mobile App (`packages/fhirant/`)

Flutter app wrapping the server for on-device use. Not published: v1.0.0 is built for direct APK release.

- **Dashboard UI**: Material 3 with server control, network info (QR code), resource counts, live request log
- **Secure mode locks the store** (HIPAA risk R1 in fhir-fli/hipaa-program `02-risk-analysis.md`: a lost phone opened every record to whoever could unlock it; Grey "yes" 2026-12-06): the store key is kept only locked, never in the clear. Each lock (`services/store_locks.dart`) is the key under AES-256-GCM with a key Argon2id makes from an administrator's password (OWASP minimum, 19 MiB, 2 passes; the username as associated data), sealed by the phone's vault (`services/store_vault.dart`, android `StoreVault.kt`): an RSA-2048 Keystore key, StrongBox or TEE, whose private key decrypts only right after the screen lock is confirmed, each time (API 30+; below, within 30 s of it). A key pair, not scarab's AES key, because the server relocks with no one at the phone: `PasswordWatch` (fhirant_server `auth/password_watch.dart`) tells the app a password proven at `/auth/login` or set at `/auth/password`, and one withdrawn by a reset, a switch-off or a role change. One more lock, under a 24-character recovery code shown once, opens the store when every administrator's password is forgotten; then an administrator is given a new password (`AdminProvisioning.recoverAdministrator`, audited as DICOM 110113/110137) and the code is replaced. Five wrong tries wait 15 minutes, before the store opens. The app opens on the gate (`state/store_gate.dart`, `screens/gated.dart`): nothing of the records, Export, Restore or Start shows before an administrator signs in; the sign-in is the Administration section's too, and when it ends the pushed screens are taken off. A store from before is locked at its first administrator sign-in, and the copy of the key in the clear is deleted. Secure mode is refused on a phone with no screen lock or no secure hardware. Removing the screen lock destroys the vault key: the store then opens only from a backup. Experimentation mode is unchanged. Checked on an emulator: `tool/store_vault_check/`
- **Administration** (Secure mode only; Grey 2026-11-21: "anything requiring the command line is wrong for this app"): `screens/administration_screen.dart` uses the gate's sign-in (above); opened without one it signs in on the phone, through the server's own `/auth/login` (lockout and audit apply); an administrator gets four tabs: Accounts (`widgets/accounts_view.dart`: list, create, approve a claim by code, reset, switch off/on, role, permissions, unlock), Apps (`widgets/apps_view.dart`: register an app with its return addresses, change, remove), Sync (`widgets/sync_view.dart`: the servers synced with, start a sync, its progress and result; the administrator signs in at the other fhirant server with an account there, `DeviceConsole.startSync`, and that session is signed out when the sync ends; a token only for a server that is not fhirant) and Search index (`widgets/search_index_view.dart`: each uploaded SearchParameter, whether it is used, and how its indexing stands, asked again every 2 s while any waits or runs; no rebuild button, a saved parameter indexes itself), anyone may change their own password, and the owner of a waiting account sets theirs and is shown the code ("I have a new account"). Every action is one of the server's routes through `DeviceConsole` (fhirant_server `lib/src/console/device_console.dart`), loopback address in the audit trail: while the app's own screen runs the server, through that server's pipeline (`FhirAntServer.handler`, asked at every request), so a write there reaches its websocket and rest-hook subscribers; otherwise through a pipeline of its own, no port, so it works with the server stopped or run by the foreground service. A second pipeline holds its own subscriptions: through it, a write pinged none of the running server's websockets (`console_write_reaches_subscribers_test.dart`). The session is in memory only and ends when the app leaves the foreground, after 1 hour idle (NIST SP 800-63B-4 AAL2), or when the server refuses its token (`state/admin_session.dart`). A sync outlives the session: the server and every console share the app's one `SyncJobs` (`ServerService.syncJobs`). The console is given the app's export directory, or the storage floor could not measure the disk and let every write through. The whole-index `$reindex` has no screen
- **Resource Browser**: JSON/YAML toggle, clickable FHIR references with navigation stack
- **MIMIC sample data**: bulk-loadable clinical data for demos
- **Android**: foreground service keeps server running when backgrounded. When the phone kills the app, Android restarts only the service; `serverTaskCallback` (`lib/src/services/server_task.dart`) then starts the server if the user left it on (`server_wanted` in SharedPreferences, set by Start, cleared by Stop), in Experimentation mode only: a locked store needs an administrator, so in Secure mode the notice says to open the app and sign in. Opening the app adopts a server already answering (`ServerState._resumeOnOpen`, a Dart `HttpClient` call to `/health`): measured on a OnePlus 2026-12-01, 4 of 4 with the rcgen certificate; with a basic_utils certificate, which a Dart client cannot read, the same code took the port over 2 of 2 (`tool/rust_trial/RESULTS.md`). Start asks for notification permission (verified on a OnePlus: once granted, the service's "FHIR ANT Server" notice was posted; before, it was hidden) and, when fhirant is not exempt from battery optimisation, shows `keep_running_dialog.dart`: a button to the battery settings list (never the direct request: Play rejected Syncthing for REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, syncthing-android issue 1039) and the steps to lock the app in Recents. Measured on a OnePlus: `tool/background_survival/RESULTS.md`
- **iOS**: server stops when app goes to background (OS limitation)

## Testing

**1,487 tests** across 146 test files, all passing (counted 2026-09-14; server recounted 2026-09-22).

- **Server tests** (1,329 tests, 134 files): `cd packages/fhirant_server && dart test`
- **DB tests** (129 tests, 6 files): `cd packages/fhirant_db && dart test`
- **App tests** (34 tests, 4 files): `cd packages/fhirant && flutter test`
- All three resolve from pub.dev; no override file is needed.

See **TESTING.md** for full inventory by file.

Server tests use `package:test` + `mocktail`, db tests `package:test`; the app uses `flutter_test`. `FhirAntDb` is mocked in server handler tests. Database tests require sqlite3 native library.

## Server CLI Options

```
--port, -p          Server port (default: 8080)
--db-path           Database path (default: data/db)
--config, -c        YAML file whose keys are these option names; the command line overrides it
--https             Serve TLS (needs --cert-path, --key-path); without it the
                    server starts only behind a --trusted-proxy, which ends TLS
--cert-path         HTTPS certificate path
--key-path          HTTPS private key path
--dev-mode          Disable authentication; implies --allow-public-key
--allow-public-key  Open the store under the public default key (throwaway
                    databases); alone, it keeps authentication on
--spec-path         FHIR spec NDJSON directory (default /app/fhir_spec)
--base-url          The URL clients reach this server by
--audit-retention-days  Days AuditEvents are kept (unset: none are removed)
--clamd-host        clamd (ClamAV) host; set, every file a client sends is
                    scanned before it is stored (unset: nothing is scanned)
--clamd-port        clamd's TCP port (default 3310)
--clamd-timeout-seconds  Deadline for one scan (default 130)
--trusted-proxy     The reverse proxy in front (address or CIDR; repeatable):
                    its X-Forwarded-For names the client, and its
                    X-Forwarded-Proto https earns the HSTS header
```

Environment variable `FHIRANT_ENCRYPTION_KEY` provides the database encryption key; `FHIRANT_JWT_SECRET` the token signing secret (else one is generated and persisted beside the database; one per server: a token names its account by the account's random key (`users.account_key`, `sub`), so another store's token opens nothing here unless that account was restored here, and then it carries the role this store gives it; with `--base-url` set each token also carries it as `iss` and `aud` and another server's is refused, RFC 9068 §4; a revocation on one server never reaches another, ASVS V10.3.3); `FHIRANT_ADMIN_USERNAME` + `FHIRANT_ADMIN_PASSWORD` seed the first administrator (else the CLI prints a one-time bootstrap token the first registration must carry).

## Code Style

Every package uses `very_good_analysis` through the repo's root `analysis_options.yaml`.

## Key Design Decisions

- **One error reply builder**: `outcome(status, IssueType, diagnostics)` in `lib/src/utils/operation_outcomes.dart`, with `exceptionOutcome` and `validationOutcome` as its two common forms, and `lookupStored` in `utils/stored_resource.dart` as the one decision for "the resource this URL names, under this caller's scope"; `searchsetPage` / `countOnlyPage` in `utils/search_page.dart` are the one way a page of results becomes a searchset Bundle (links from `SearchLinks.page`, total null under `_total=none`). `findByCanonical` / `findOneByCanonical` in `utils/canonical.dart` are the one search by canonical URL (`url|version` split there), and `readOperationParameters` / `parametersToMap` in `utils/parameters_body.dart` the one reader of an operation's input. Handlers do not define their own; 14 private helpers of six shapes were replaced on 2026-09-22 (PR #7)
- **One PBKDF2**: fhir_db's `pbkdf2` (PBKDF2-HMAC-SHA256, known answers in fhir_db `test/pbkdf2_test.dart`) derives the database key and the backup key (`BackupCrypto`); no other loop (REVIEW-2026-09-17 ST6)
- **Files are scanned before they are stored** (OWASP ASVS 5.0.0 V5.4.3): with `--clamd-host` set, every base64Binary value in a client's resource (found by type, `utils/file_data.dart`) goes to clamd before the write, through `fileRefusal` (`utils/file_refusal.dart`), at create, update, conditional update, PATCH and every Bundle entry. A match is 422 `business-rule`, and so is a password-protected zip, PDF or Office file (`AlertEncrypted`), with a reply asking for it without the password; no answer from clamd is 503 `transient`, never stored unscanned. docker-compose runs `clamav/clamav:1.5.4` beside the server with `clamav/clamd.conf`. `$restore` scans every resource in the backup, both formats, before anything is written: an infected one is left out and listed, clamd down is 503 with nothing restored. The phone has no scanner
- **A file must be the type it declares** (OWASP ASVS 5.0.0 V5.2.2): before the scan, and with no scanner too (the phone), `fileRefusal` checks each Binary, Attachment and Signature file against its `contentType`/`sigFormat` (`utils/file_type.dart`: WHATWG MIME Sniffing byte patterns, UTF-8 text that is not HTML, JSON/XML that parses). The list is 15 types: 14 from the published examples and fhirant's own uses (PDF, PNG, JPEG, GIF, MP3, text, CQL, ELM, JSON, JSON Patch, XML, XML signature, JWS), and `message/mls` for tremulator (RFC 9420 §6: version mls10, then wire format 1-5); HTML, XHTML, office files and archives are 422. A PNG, JPEG or GIF over `maxImagePixels` (89,478,485, Pillow's limit; V5.2.6), or whose header gives no size, is 422 too; only headers are read Data with no type where R4B requires one is 400; a value with no type field is judged by its bytes
- **Writes stop before the disk is full** (OWASP ASVS 5.0.0 V5.2.4, met by the disk rather than a per-user quota): `StorageFloor` (`services/storage_floor.dart`) refuses a write 507 `no-store` when it would leave less free than min(5%, 500 MiB), Android's low-storage line, plus the size of the current resources' JSON, the room `$export` needs. `$export` may use that room; `$backup`, `$reindex`, `$restore` must fit above the line; reads and compute-only operations are never refused. Every route is classified in `storageNeedOf`; a new route must be added to `every_route_meets_the_storage_floor_test.dart`. Free space is `statvfs` on Linux/Android only. On by default; `--no-storage-floor`, `keepStorageFree: false`.
- **An administrator never chooses or holds a user's password** (OWASP ASVS 5.0.0 V6.4.1, V6.4.6; `auth/owner_claim.dart`): creating an account (`/auth/register` after the first) or resetting one (`/admin/users/<id>/password`) gives it a password nobody holds (`unusablePassword`), ends every session, and makes it wait 12 hours for its owner (Keycloak's admin-action default). The owner sends their own password to `POST /auth/claim` and is shown an 8-letter code (RFC 8628 §6.1 alphabet `BCDFGHJKLMNPQRSTVWXZ`); the administrator types it into `POST /admin/users/<id>/approve`. A wrong code drops the held password (one try per code); a later claim replaces an earlier one, so anyone who knows the username can, by claiming between the owner's claim and the approval, make the owner send again (one held claim, not several: several slots could be filled ahead of the owner at any time in the 12 hours); nothing is held or approved after the wait. An administrator cannot reset its own password (409; it uses `/auth/password`): a sole administrator doing so locked every administrator out. An authorization code carries the account's token generation (`authorization_codes.token_generation`, schema 28) and one from before a reset or other account change is `invalid_grant` at `/auth/token`. Stored in `users` (schema 28): `awaiting_owner_until`, `claim_password_hash`, `claim_salt`, `claim_code`. Not stopped, accepted by Grey 2026-11-09 for a phone with no outside channel: an administrator who files a claim itself and approves it; both steps are audited. The first administrator still chooses its own.
- **`$sync`: the level above decides** (`lib/src/sync/`; Grey 2026-12-15, replacing the two-equal-servers merge of 2026-10-30 and 2026-11-19): the cloud server is the top of the chain and the ground server the parent of the phones; the lower side starts every sync. Up: every version saved on the lower side since the version the last sync left each record at (`sync_pairs`), oldest first, less those that changed nothing, goes to `$sync-up` with the version above they build on (`base`: the pair's remote version, which is what the level above answered as `sentAs` after the last upload, else the version last taken down). The level above works out what each changed (Grey 2026-12-19; `upChain`): it compares each with the one before it, the first with `base` in its own history, and dates each change when that version was saved (a phone's `meta.lastUpdated`; a relaying server's `local-saved-at`), and the times of the values replaced are its own times at `base`. A `base` it does not hold leaves every field changed over a value of unknown time, so each clashes with a value held; no `base` means the version made the record. The level above settles each record and keeps the result (`decide.dart`): the newest save wins, field by field for `Patient`, `Practitioner`, `Organization` and `Location` (`fieldByFieldTypes`; a field is a top-level element or any part of `meta` but `versionId`/`lastUpdated`; a list is one field), whole record for every other type, so a drug from one phone never pairs with a dose from another (Grey 2026-12-07). An equal time keeps the level above's value. A delete against an edit: the later wins. Every version sent is kept (Grey 2026-12-08, HIPAA R18; 2026-12-19): when the record kept from one differs from it (it lost a field, or a merge holds a newer value it never had), the version as sent is written into the history first, marked `local-sent-copy` (fhirant_db `local_save.dart`), then the record kept; `sentAs` names the version holding it as sent. A relaying server's own copies (its meta mark; a delete's `sentCopy` part) are kept above as history only, never settled again. A save time a server takes as 0 is kept as it was in its `local-saved-at`, marked `local-clock-ahead`, so every level above takes it as 0 too while both servers still match the save. A copy is never "the version before" when times are worked out. A clash is reported only when the field's time above is not the one the lower side replaced. A change to a field nothing above changed since the lower side's base (`changedAboveSince`, read from values) is no clash and is taken whatever its time; a delete or whole record likewise when nothing changed above (Grey 2026-12-20: saves at 0 tied and lost). A time more than 5 minutes ahead of the level above's clock counts as 0 and wins no clash (Actual Budget's `maxDrift`; Grey 2026-12-07 on OpenEvidence's ruling); the server keeps the real time with a `local-clock-ahead` mark, never 1970, so both servers still match the save (Grey 2026-12-20). Nobody resolves a clash by hand (Grey: "waste of time, subjective"). Field times are worked out from history (`timesThrough`): each version's changed fields at its `local-saved-at` (fhirant_db `local_save.dart`; the server that settles a version marks a time more than 5 minutes past its own clock `local-clock-ahead`, so it counts as 0 at every level; a stored time is never judged again against another server's clock), else at its save here. Phones keep no times. A ground server takes the cloud's whole history (`$sync-down` `history` from the version it holds through, `sync_pairs.took_version`, fhirant_db schema 46), so it works out the same times; a version with a later twin (same content, same save time and mark) and a non-copy between is never the version before (the cloud placed it later); nor is one with a later twin the cloud marked ahead of its clock where it is not (the same save, 0 there), nor a same-content save between such a version and its twin (a save that changed nothing, never sent up). Clashes over the specification's own copy are not listed (no one saved it). The level above writes every record of a call in one history Bundle through its own router as the caller (`syncLocalHandler`: scopes, audit, file scan, storage floor), each record's oldest entry carrying `If-Match`, the times rows in the same commit (`SyncWrittenHook`); refused whole, each record goes alone, and a record changed meanwhile (412) is read and settled once more. Down: the current record of everything the level above changed since the last sync (`_history?_since`) and of everything saved below since, by `$sync-down`, replaces the copy below in one transaction (one each when refused), a server below keeping the times rows in the same commit; no merge below. A record saved below after its versions went up is left as it is and goes up next time (Simple.org: the phone never overwrites a record waiting to upload). A side read whole takes down a record its pair says it holds and it does not (a store restored from before the sync). Ids are kept, and `meta.source` is carried as the original has it, never added (R4B resource.html). `AuditEvent` and `Subscription` are not synced, nor a record whose newest version carries the specification tag (`isSpecVersion`): an administrator's edit drops the tag and then it syncs, and wins over the level above's untouched copy, which has no times. A device's sync also leaves `SearchParameter` alone (`deviceSkippedTypes`; 421 were refused twice each on the phone 2026-12-10, `tool/device_checks/runs/2026-12-10-r3/NOTES.md`). The history cursors (`sync_peers`) move only when every record went through; a side whose clock reads before its cursor is read whole; `_since` is at-or-after at every level. A peer entry whose type is not an R4 resource type or whose id breaks the `id` grammar stops the sync; a peer URL with a user name or password is refused. The level above must be fhirant: a server without `$sync-up` cannot settle (the Sync tab's "not fhirant" token option is gone). `$sync-up` and `$sync-down` are root data operations: a caller needs a user or system scope on `*`. One sync at a time on the device: the running sync holds a lease in the store (`sync_lease`, schema 33), renewed every 30 s; one not renewed for 2 minutes is taken over, and a run whose lease was taken stops before its next write (`SyncLeaseLost`). The peer's 429 is waited out (`Retry-After`). Tests: `test/sync/decide_test.dart` (the rule), `test/integration/server_sync_test.dart` (two servers), `test/integration/sync_chain_test.dart` (cloud, ground and two phones)
- **Live updates to phones** (`fhirant_server/lib/src/live/`; SYNC-PLAN F2, Grey 2026-12-21): HL7 Subscriptions R5 Backport STU 1.1.0 for R4B, websocket channel, full-resource only, on one topic `http://fhirfli.dev/fhirant/SubscriptionTopic/records` (every record the person may read, created, changed or deleted; the types the sync skips are skipped). A person creates a Subscription with that criteria and `channel.payload` `application/fhir+json`; the server records them and their phone as its owner once the write is saved, and only the first (another person's update does not move it; a refused write claims nothing) (table `live_subscriptions`, schema 47, with the event count). `GET|POST Subscription/[id]/$get-ws-binding-token` gives the owner alone, on that phone, a single-use token valid 1 h, which is how long the binding lasts (renewed by binding again on the same socket). On `/ws`, opened as the owner, `bind-with-token <token>` is answered with a handshake Bundle; then each change is one history Bundle numbered by `eventsSinceSubscriptionStart` (counted in the store before sending, only for records the owner may read), and a heartbeat every 60 s (`LiveUpdates.beat`). The person's session is checked by the same checks every request makes (`userSessionNow`, token_bound.dart) at each send and heartbeat. `GET|POST Subscription/[id]/$status` answers a searchset with one `query-status` SubscriptionStatus and the count. Deleting the Subscription forgets its owner and count and closes its sockets at once, also mid-batch. Signing out (`/auth/logout` by access or refresh token, or `/auth/revoke`) closes that person's sockets on that phone. The count follows what the owner's account may read now; each socket is sent only what its own bound session may read. Status entries have a `urn:uuid` fullUrl; a version 1 is sent as POST/201, later ones PUT/200, a delete DELETE/204. A reader confined to a patient is judged by every stored version (`_placeFor`): the version written in the compartment is sent; a record that was ever in it and is now not is counted, not sent, so the gap makes the phone sync (its delete is sent); another patient's record is not counted. Close codes (`LiveClose`): 4000 binding expired, 4001 access ended, 4002 Subscription ended, 4003 store restored, 4004 server stopping. Local-save marks are stripped before sending. A Bundle that writes a record several times sends it once, at its newest. R4 criteria Subscriptions keep their bare `ping :id` and never hear of deletes.
- **A phone's live updates** (`fhirant_server/lib/src/sync/live_client.dart`, `MainServerSync.live`; SYNC-PLAN F2): `live(mainServer:, certificate:, person:)` returns a `Stream<LiveEvent>` for the person signed in now. Listening makes their Subscription at the main server the first time (one per person per phone, kept in fhirant_db `live_here`, schema 48; made again once when the main server answers 403/404/410 for the one kept), asks `$get-ws-binding-token`, connects only to a `wss` url at the main server's own host and port (the person's token goes with it), binds, then syncs once (`startAsPeople` for that person) while updates are held, then takes each update in number order with `Synchronizer.takeLive` under the store's sync lease (a sync running in the process is waited for): the down step's rule, so a record changed on the phone since it last went up stays and goes up next sync, and a version not after `sync_pairs.remote` is left alone. Events: `LiveConnected`, `LiveSynced(report)`, `LiveApplied(keys, report)`, then one end: `LiveSyncNeeded(reason)` (gap, heartbeatsMissed after `liveQuiet` (150 s) of silence, serverClosed, refused for the main server's own no (a 4xx, or a websocket named elsewhere): wait for the next sync that gets through, unreachable when it could not be reached, answered 5xx or 429, or did not answer a request, the websocket upgrade or the bind within `liveHandshakeWithin` (30 s): retry with backoff. Ending or cancelling a run closes its two clients first, so a sign-in, binding request or upgrade still waiting is called off at once, accessEnded on close code 4001, syncFailed) or `LiveClosed` (`forget(person)`, or `live()` started again for them). It never reconnects by itself. The binding is renewed on the same socket `liveRenewBefore` (5 min) before it ends; the renewed bind's handshake count is checked too. `forget(person)` also deletes their Subscription at the main server with the kept sign-in (best effort; one left is bound again next sign-in). Cancelling closes the socket, stops the sync it started, and completes once no write is under way and the lease is released. Any account that may read Subscriptions, a read-only one included, may create its own live-update Subscription (`POST Subscription`, websocket, the live topic) and no other: `mayCreateOwnLiveSubscription` lets the request through and `storeRefusal(creating: true)` checks the resource (Grey 2026-12-22: "If you can read something, they should be able to see updates"; Medplum's access-policy guide asks the same of every websocket user, `Subscription?type=websocket&author=%profile`, granted there by an administrator). A person only: an app's token is refused. It may not change or delete it. The server keeps one live Subscription per person per phone: when one gets its owner, any older one with the same owner is deleted (`LiveUpdates.recordOwner`), since each costs a store write on every write here.
- **Live updates for devices** (`live/live_updates.dart`, `sync/nudge_client.dart`; Grey 2026-12-24): a device signed in as itself (client_credentials, registered as a device) may make its own websocket Subscription with content `empty` on `http://fhirfli.dev/fhirant/SubscriptionTopic/phone-people` (something changed about who may sign in on it: approve, refuse, deactivate or activate of a person asked on it; `LiveUpdates.nudge`), or on the records topic when its registration keeps this server's records (`keepsRecords`). Its owner is `{"device": clientId, "topic": topic}`; one per device per topic, the older deleted. Each event is a Bundle with the SubscriptionStatus alone and no focus (Backport payloads.html, empty: "a server SHALL NOT include references to resources"); the device runs its normal sync. A device is not told of its own writes (the writer's client_id). The registration is checked at bind, at each send and at each heartbeat; a device removed or no longer keeping the records is closed with 4001. A person may not use the approvals topic, a device may not use full-resource; either is made with status `error`. `MainServerSync.watchApprovals` (a phone while someone waits; Scarab opens it) and `watchRecords` (the ground server, from records_upload.dart) give a `Stream<NudgeEvent>`: `NudgeConnected`, `NudgeChanged`, then `NudgeEnded(reason, detail)`; a heartbeat counting an event not heard is a change too. They never reconnect by themselves; records_upload retries after 1 s doubling to 64 s. Precedent: CouchDB continuous replication (the changes feed carries ids, the replicator fetches).
- **The clock check** (`fhirant_server/lib/src/sync/clock_check.dart`, Grey 2026-12-23): this device's clock against others', kept in `clock_readings` (fhirant_db schema 49, device-only, never in a backup). Readings: the level above's, from the `Date` of each sync's first `_history` answer (`SyncClient.scan` returns `ahead`), and each signing-in device's, from the `iat` its signed sign-in now carries (`DeviceIdentity` adds it; `checkClientAssertion` records it and names both clocks in a refusal for time). `clockCheck(db)` believes the level above's reading of the last hour first, else the middle of at least 2 phones' (with an even count, the middle reading nearer zero, so one phone cannot move it); a reading stamped after now (taken while this clock was ahead) never counts; only a quick answer (10 s, `clockReadingRoundTrip`) gives a cloud reading; only apps registered as devices give phone readings; `clockIsOff` = more than 1 minute (past about 2 minutes behind, every phone sign-in is refused: exp is the phone's time + 4 min, skew 1 min). The app shows `ClockBanner` (Material 3 banner, never blocking) at the top of the dashboard with "Set date and time" (MainActivity `dev.fhirfli.fhirant/settings` → `Settings.ACTION_DATE_SETTINGS`). Precedent: CommCare's `driftInterceptor` + "Incorrect Time" dialog.
- **Records go to the receiving server on their own** (`sync/records_upload.dart`, HIPAA R3; Grey 2026-12-24: no timer): while the server runs, once at start, each time a record is saved here by anyone but its own sync (`SubscriptionService.onChange`; the types `syncSkippedTypes` and `deviceSkippedTypes` start nothing), and each time the receiving server says over its socket that something changed there (`MainServerSync.watchRecords`, below), it syncs as itself (`MainServerSync.startAsServer`) with the server its access log goes to (Access log tab), which is the level above it. The receiving server's administrator ticks "Keeps this server's records" on its registration, or each run stops at the sign-in and says so. How the last run went is in `audit_forwarding.records_*` (fhirant_db schema 40) and on the Sync tab. Measured 2026-12-15 on one laptop, the same tool on main and on this design (`tool/idle_sync_cost_2026-12-09/result_main_2026-12-15.txt`, `result_upper_decides.txt`): 1,000 new patients, first sync 25.2 s before and 20.2 s now; the next sync with nothing changed 5.5 s before and 0.85 s now, then one `GET _history` each, under 0.1 s
- **Type and system history pages by position**: the order (newest first, then version, type and id, a total order) is two indexes (fhirant_db schema 30, `idx_resources_history_order`, `idx_resources_order`), and each `next` link carries `_cursor`, the last row's position, so a page costs the same at any depth (1 ms against 395 ms by offset at depth 1.87 million, measured 2026-11-20). The total is on the first page only. `_at` and a patient compartment still page by `_offset`; a `_cursor` with either is 400
- **Resources stored as JSON strings** in the database, deserialized via `Resource.fromJson()`
- **A file store opens through `applyStoreCipher`** (`fhirant_db/lib/db/store_cipher.dart`): first fhir_db `waitForWriters` (a write, or an open, that meets another connection's write waits up to 10 s by the clock; the service and the screens each open the store; `PRAGMA busy_timeout` gave up after 115 ms with Dart's profiler on, measured 2026-11-25), then cipher, `legacy = 4`, key, then `main.journal_mode = WAL` and `main.synchronous = FULL` (7.9 ms per commit measured, against 23.8 with a rollback journal; NORMAL would trade the last commits on power loss for 0.5 ms and is not set). A backup ATTACHed to the connection stays a plain single file.
- **Version ID = a counter** — `fhirDao.versionIdAsTime = false` (fhirant_db.dart), so each save's version id is the previous one plus one
- **IDs auto-generated** if missing via `newIdIfNoId()`
- **Search parameter extraction is generated code** — `search_parameters.dart` is produced from FHIR SearchParameter definitions, do not edit by hand
- **All FHIR resource types** are valid URL path segments and map to `R4ResourceType` enum values
