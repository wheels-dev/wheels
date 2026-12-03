# Wheels request-serving benchmark — corrected pilot, 2026-12-01

**Status: corrected pilot only.** The equal-work harness and re-run are below.
This is **not** the full §6 protocol: 1-vCPU cgroup isolation, k6, the
20-minute ramp, the 5-minute steady profile, and the RustCFML serving leg are
parked behind this fix. This document replaces the earlier pilot numbers.

## Inherited from wheels-221

The full protocol was previously marked not executed because it requires
1-vCPU/4-GiB container isolation, k6, the 20-minute ramp and 5-minute steady
profiles, and a RustCFML SQLite leg — roughly 4–6 hours and a Linux 1-vCPU
run. That status is unchanged by this harness fix; it is parked as its own row.
This document exists so the parked run does not start from unequal legs.

## What was wrong in the earlier pilot

The two legs did different work:

- Wheels `/bench/list` used `findAll(order="id", maxRows=20, page=1)`. `page=`
  takes Wheels' pagination branch: COUNT, pagination-ids, rows — **three
  queries** — and the registered `perPage` default of 10 returned a **10-row
  page**, not 20.
- `bench-plain.cfm` ran **two queries** (20-row list + detail) and serialized
  **21 rows**.

The old "+1.8 ms p50 / +2.0 CPU-ms" therefore mixed framework cost with
pagination machinery against a **larger** plain payload. Two old cells were
also wrong: the plain-leg p99 median was **21.9 ms** (not 16.9) and the plain
achieved-RPS median was **49.8** (not 49.9). The old CPU description
("host-relative and includes shared host activity") was wrong; see below.

## Corrected contract (verified, not assumed)

Both legs now return:

```json
{"items": {"COLUMNS": ["ID","NAME","BODY"], "DATA": [20 rows]},
 "detail": {"id": 1, "name": "item 1", "body": "..."}}
```

- 20 list rows + 1 detail row, identical field names; verified by requesting
  both endpoints and parsing the JSON (20 rows / 20 rows, same three columns,
  same detail fields).
- **Two SQL statements per request on both legs** (20-row list + detail). The
  count is read from the two call sites; no SQL logger/statement counter was
  captured (not cheap in this harness), so it is code-path verified, not
  observed in a query log.
- Pagination is deliberately **not** measured; `page=` was removed from the
  Wheels leg. This is a documented scope decision, not a hidden difference.

## Method (corrected run)

- App: demo app + `bench_items` (200 rows) in its H2 test DB; **production**
  environment (`config/environment.cfm` set to `production` for this run), so
  `showDebugInformation=false` and `strictArguments="off"` on the Wheels leg.
  The old pilot ran the checked-in development environment, where `$debugPoint`
  instrumentation and `$checkArguments` validation ran on the Wheels leg only.
- Engine: Lucee 7.0.5.41 local CLI server; warmed once per URL before the run.
- Host: macOS arm64, 24 CPUs / 270 GB Docker Desktop host; **not** a dedicated
  1-vCPU Linux host. No container CPU cap was active for this corrected pilot;
  the full protocol will add it.
- Load: hand-rolled Python `loadgen.py` (k6 was not available); **3 rounds ×
  50 RPS × 10 s**, 8 concurrent workers. The old pilot ran 3× ten-second runs;
  this is the same pilot shape, not the §6 profiles.
- Order: warm both; then alternate **Wheels, plain, Wheels, plain, Wheels,
  plain**, so drift/thermal effects are spread across both legs rather than
  landing inside one leg. The run is still sequential and n=3.
- Latency is **client-side**: `loadgen.py` times `urlopen` around the request,
  so generator scheduling and localhost overhead are included. It is not a
  server-side instrument and is not directly comparable to a server timer.
- CPU % is **process-relative**: JVM user+system CPU seconds / wall seconds,
  i.e. percent of one core (100 = one saturated core). It is not a host-wide
  percentage; the "includes shared host activity" wording in the old doc was
  wrong.

## Results (new output, not copied forward)

### Wheels `/bench/list` (2 queries: 20 rows + detail)

| run | achieved RPS | p50 | p95 | p99 | errors | CPU % | CPU ms/req |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 50.0 | 8.8 ms | 24.0 ms | 27.5 ms | 0 | 82.8% | 16.56 |
| 2 | 49.5 | 9.7 ms | 23.8 ms | 28.5 ms | 0 | 62.3% | 12.59 |
| 3 | 49.8 | 15.3 ms | 25.8 ms | 28.8 ms | 0 | 63.5% | 12.74 |
| **median** | **49.8** | **9.7 ms** | **24.0 ms** | **28.5 ms** | **0** | **63.5%** | **12.74** |

### Plain CFML `/bench-plain.cfm` (2 queries: 20 rows + detail)

| run | achieved RPS | p50 | p95 | p99 | errors | CPU % | CPU ms/req |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 50.0 | 7.6 ms | 16.1 ms | 22.2 ms | 0 | 37.7% | 7.53 |
| 2 | 49.9 | 10.2 ms | 19.9 ms | 24.6 ms | 0 | 41.3% | 8.27 |
| 3 | 49.8 | 7.3 ms | 14.8 ms | 19.3 ms | 0 | 43.1% | 8.66 |
| **median** | **49.9** | **7.6 ms** | **16.1 ms** | **22.2 ms** | **0** | **41.3%** | **8.27** |

Prior-table corrections: the old plain-leg p99 median should have been **21.9**
(the old doc printed 16.9), and the old plain-leg achieved-RPS median should
have been **49.8** (the old doc printed 49.9). This re-run supersedes both; no
old cell is carried forward.

The plain control moved ~2× between the pilot and corrected sessions (median
p50 3.5 → 7.6 ms, CPU/req 4.28 → 8.27) even though its SQL work is unchanged.
**Absolute values are therefore not comparable between the two documents; only
within-run comparisons are valid.** The retained evidence is the within-run
CPU/req separation in the corrected run (12.59–16.56 vs 7.53–8.66).

## What is robust

- **CPU per request** separates cleanly: Wheels 12.59–16.56 ms/req vs plain
  7.53–8.66 ms/req (median +4.47 ms, ~+54%). This supports the direction that
  the Wheels path costs materially more CPU on the same two queries.
- **p50 does not separate cleanly in this corrected run**: Wheels 8.8–15.3 ms
  vs plain 7.3–10.2 ms — the ranges overlap (8.8–10.2). The old pilot's
  no-overlap p50 claim does **not** survive the equal-work re-run; do not
  repeat it.

## One-request profile

Still only two components (cold sample): `GET /bench/profile` returned
`{"dbListMs":3,"dbDetailMs":6,"totalMs":9}` in the pilot. The five-way
DB / engine+CFC dispatch / routing+DI / ORM hydration / view-rendering split is
**not done** and remains parked with the full protocol.

## RustCFML

The pilot's H2 failure was `500 Wheels.DataSourceNotFound` on `/bench/list`
because H2 needs a JVM datasource broker. A follow-up SQLite attempt (same app,
`dataSourceName="wheelstestdb_sqlite"`) made the **Wheels endpoint work on
RustCFML v0.751.0**: `/bench/list` returned 200 with the 20-row + detail
contract. The plain-CFML baseline is still unavailable: `/bench-plain.cfm`,
`/bench-plain/`, and `/bench-plain/index.cfm` all returned 404 with
`Wheels.ViewNotFound`, because RustCFML's router does not serve standalone
`.cfm` files or directory indexes. So RustCFML can run the Wheels leg, but the
without-Wheels baseline — and therefore the engine-vs-framework split on
RustCFML — is not measurable with this harness. This does not change any pilot
number.

## Conclusion

The corrected equal-work pilot still **leans toward §6 branch B — framework /
engine CPU is material** — because the Wheels CPU/request is ~54% higher on
identical work. It does **not** establish the branch: the p50 ranges overlap,
the host has no container CPU cap, the run is 10 s not 20 min/5 min, and the
five-way profile is missing. Treat this as a corrected harness and a CPU
signal, not the §6 measurement.

**Unverified:** 1 vCPU / 4 GiB container isolation; k6; 20-minute ramp;
5-minute steady; RustCFML SQLite serving; five-way profile; a dedicated Linux
1-vCPU host.
