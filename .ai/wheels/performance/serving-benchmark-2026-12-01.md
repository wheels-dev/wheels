# Wheels request-serving benchmark — pilot, 2026-12-01

**Status: pilot only.** This is the cheap experiment recommended in
`rust-rewrite-analysis.md` §6, but it does **not** complete the §6 protocol. The
numbers below are a short local pilot on Lucee 7; the requested 1 vCPU / 4 GiB
isolation, 20-minute ramp and 5-minute steady profiles, and a valid RustCFML
serving leg were not run. Harness: `tools/bench/serving/`.

## Method

- App: demo app + `bench_items` (200 rows, `id/name/body`) in its H2 test DB,
  with `GET /bench/list` (20-row page) and `GET /bench/detail?id=N` through the
  Wheels model layer. Plain baseline: `public/bench-plain.cfm`, the same two
  SQLite/H2 queries without Wheels dispatch.
- Engine: Lucee 7.0.5.41 (local CLI server), warmed before each run.
- Host: macOS arm64, 24 CPUs / 270 GB; **not** the 1 vCPU / 4 GiB target. No
  container CPU cap was applied, so CPU % is host-relative and includes shared
  host activity.
- Load: Python `loadgen.py` (k6 not installed), **3 runs × 50 RPS × 10 s**,
  8 concurrent workers; successes and errors counted.
- CPU: process CPU seconds via psutil around each run; CPU % = CPU seconds /
  wall seconds; CPU per request = CPU seconds / successful requests.

## Results (three runs)

### Wheels `/bench/list`

| run | achieved RPS | p50 | p95 | p99 | errors | CPU % | CPU ms/req |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 50.0 | 5.4 ms | 12.3 ms | 15.6 ms | 0 | 38.7% | 7.74 |
| 2 | 49.9 | 5.1 ms | 11.6 ms | 16.9 ms | 0 | 31.2% | 6.26 |
| 3 | 49.8 | 5.3 ms | 10.4 ms | 14.2 ms | 0 | 25.0% | 5.02 |
| **median** | **49.9** | **5.3 ms** | **11.6 ms** | **15.6 ms** | **0** | **31.2%** | **6.26** |

Spread: p50 5.1–5.4 ms; CPU/req 5.02–7.74 ms.

### Plain CFML `/bench-plain.cfm`

| run | achieved RPS | p50 | p95 | p99 | errors | CPU % | CPU ms/req |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 49.8 | 3.5 ms | 8.4 ms | 12.2 ms | 0 | 14.9% | 3.00 |
| 2 | 50.1 | 3.5 ms | 7.5 ms | 21.9 ms | 0 | 21.9% | 4.38 |
| 3 | 49.8 | 3.8 ms | 18.9 ms | 161.8 ms | 0 | 21.3% | 4.28 |
| **median** | **49.9** | **3.5 ms** | **8.4 ms** | **16.9 ms** | **0** | **21.3%** | **4.28** |

The Wheels path costs roughly **+1.8 ms p50** and **+2.0 ms CPU/request** over
the plain path at this load; the p99 spread is noisy (run 3 had a 161.8 ms
outlier), so treat the tail as inconclusive.

## One-request profile

`GET /bench/profile` instrumented one cold request:

```json
{"dbListMs":3,"dbDetailMs":6,"totalMs":9}
```

That is a **two-component** split (DB list/detail queries vs the rest). It does
not separate routing/DI, ORM hydration and rendering as §6 asks; the endpoint
returns JSON (no view render), and the sample is cold. At 50 RPS the p50 was
5.3 ms, so the DB share is not dominant in the measured request path; the
framework/engine residual is material. This is not the five-way profile.

## RustCFML

RustCFML v0.751.0 boots the app root (`GET /` 200), but the benchmark route
fails:

```text
GET /bench/list -> 500 Wheels.DataSourceNotFound: The data source could not be reached.
GET /bench-plain.cfm -> 404
```

The app's H2 datasource is not reachable on the JVM-free engine, and the plain
`.cfm` path is not served. **No valid RustCFML serving leg was run**; narrowing
the app to SQLite would be a different measurement, so it was not substituted.

## Conclusion (honest)

The pilot **leans toward §6 branch B — framework/engine CPU is a material
share** — because the Wheels path adds ~2 ms CPU/request (~47% over plain) and
~1.8 ms p50 on the same engine and tiny read workload. It does **not** establish
the branch: the database was not isolated, the host was not 1 vCPU, the profiles
were 10 s instead of 20 min/5 min, and the five-way split is missing. Treat it as
a harness and a signal, not the measurement §6 asks for.

**Unverified:** 1 vCPU / 4 GiB isolation; 20-minute 1→2,000 RPS ramp; 5-minute
50 RPS steady; three full-protocol runs; routing/DI, ORM hydration and view
rendering split; RustCFML serving (unsupported by the H2 datasource); k6 (used
Python loadgen instead).
