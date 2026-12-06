# The phone server hang: a store deadlock in fhir_db 0.16.4 (2026-12-05)

The hang of 2026-12-04 (`tool/device_checks/RESULTS.md`, "The server
stopped answering twice") happens every time a search and a transaction
Bundle arrive together just after Start, on the builds before and after
the Rust change (#136), so that change is not involved (measured below).

## Mechanism (the probe below reproduces it; read from fhir_db 0.16.4)

`FhirDb.customSearchParameters` (`lib/src/fhir_db.dart` line 115) keeps
one shared Future for loading the uploaded search parameters, and the DAO
awaits it before every save, delete and search. The load ends with a
SELECT. A caller outside any transaction starts the load (a search); a
transaction opens before that SELECT runs (a transaction Bundle) and
awaits the same Future; the SELECT waits for the transaction to end. In
the probe, neither the transaction nor the outside caller ever finished.
With the registry loaded first, the same pair finished. The load runs on
the first save or search after the connection opens, which fits both
hangs coming within seconds of a Start. `CreatedOnFirstUse` (same
package) shares a Future the same way; not probed on its own.

Not measured: why /health stops answering too (my hypothesis: its audit
write queues behind the open transaction) and why Stop sat at
"Stopping...".

## Measurements

`store_race_probe_test.dart` (copied into `packages/fhirant_db/test/unit`
to run; fresh store file each test, 10 s limit; `probe2.log`), same
isolate and `createInBackground` alike:

| Case | Result |
|---|---|
| Transaction save alone | completed |
| Registry loaded first, then save outside + transaction save | both completed |
| Registry load started outside, then transaction save | both time out |
| Save outside, then transaction save, no gap | both time out |

Phone (OnePlus CPH2749, Experimentation mode, `phone_race.py`): each try
force-stops the app, opens it, taps Start, waits for /health, then sends
a one-Patient transaction alone (control) or together with
`GET /Patient?family=race`. 20 s limit; /health asked after with 5 s.
`race.tsv`:

| Build | Transaction alone | Transaction + search |
|---|---|---|
| a61ec43 (after #136) | 5 of 5: 200 in 0.31-0.34 s, /health 200 | 5 of 5: no answer to either, /health no answer |
| 863d7f8 (before #136) | 3 of 3: 200 in 0.30-0.34 s, /health 200 | 3 of 3: no answer to either, /health no answer |

Hung process: 49 threads, all sleeping, no Dart worker thread
(`threads_race1.txt`), as on 2026-12-04. The app's lock file has the same
fhir_db on both builds.

`void_overlapping_runs/`: a first set run while a stray copy of the loop
was still driving the phone, two loops at once. Not counted.

Left: Patient/race-1 deleted (410), server stopped, app force-stopped,
a61ec43 installed, adb forward removed (`cleanup.log`).

## How long the load takes

Laptop, empty store, 5 fresh stores each (`load_time.log`,
`load_split*.log`; probes `load_*_probe_test.dart`, run from
`packages/fhirant_db/test/unit` or `packages/fhirant_server/test`):

| Step of the first load | Time |
|---|---|
| Whole first load | 113-162 ms (a later call 0.2-1.4 ms) |
| The change counter's first use (creates its table and 3 triggers) | 78-92 ms |
| Taking up an unfinished re-index (`searchParameterIndexing.resume`) | 32-39 ms |
| The rest: FHIRPath engine and the SELECT | 0.8-1.8 ms (31 ms the first time in a process) |

FHIRPath engine alone: 24 ms the first time in a process, then
0.2-1.0 ms; the SELECT 0.1-1.1 ms. So the time is setup on first use,
not reading parameters (none were stored).

Phone (`phone_first_search.py`, `first_search.tsv`, 5 fresh Starts):
first search after Start 0.106-0.123 s, the next 0.008-0.018 s, /health
0.012-0.033 s.

## The list built again after an upload: no freeze

Read from the code, the rebuild after a SearchParameter upload looked
open to the same freeze. Tested (`reload_probe*_test.dart`,
`reload_probe*.log`): two connections to one file, both past their first
setup; B saves a SearchParameter, then A sends a save and a transaction
together. 30 of 30 completed, and A's list was rebuilt each time. The
reading was wrong for this case, or its window is too small to hit; only
the first setup after opening froze.

## With the setup done first: no freeze (phone)

`phone_race.py` mode `warm` (`race_warm.log`): after Start, one search
alone, answered, then the same search + transaction pair. Alternated
with the plain race, 5 tries each, a61ec43: warm 5 of 5 answered (200 in
0.22-0.50 s, /health 200); plain race 5 of 5 frozen. Matches the store
probe's "registry loaded first" row.

Cleanup: Patient/race-1 deleted again, server stopped, app
force-stopped, adb forward removed.
