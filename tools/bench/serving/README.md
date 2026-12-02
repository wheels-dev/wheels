# Request-serving benchmark harness

Pilot harness for the experiment recommended in
`.ai/wheels/performance/rust-rewrite-analysis.md` (PR #4727): measure a Wheels
list/detail route against a plain-CFML endpoint on the same engine, with the
Laravel-benchmark shapes (list + detail, 200 rows, no writes).

## Response contract

Both legs must return the SAME shape:

- `items`: a 20-row query with columns `ID, NAME, BODY`;
- `detail`: one row with fields `id, name, body`;
- exactly two SQL statements per request (20-row list + one detail row).

Pagination is deliberately **not** measured: `Bench.list` calls
`findAll(order="id", maxRows=20)` without `page=`, so it does not take Wheels'
COUNT + pagination-ids path. `bench-plain.cfm` runs the same two queries.
Changing either side's row count, fields or query count breaks comparability.

This is a benchmark, not a test. It is not wired into CI.

## Environment (required)

Before measuring, set **production** mode in the scratch app's
`config/environment.cfm`:

```cfm
set(environment = "production");
```

The demo app ships `development`. Development adds `$debugPoint`
instrumentation and `$checkArguments` validation to the **Wheels leg only**, so
following the fixtures in the checked-in mode measures a different, asymmetric
workload and will not reproduce the recorded numbers.

## Fixtures

`fixtures/` contains the demo-app additions used for the pilot:

- `BenchItem.cfc` — model mapping `bench_items`
- `Bench.cfc` — `list`, `detail`, `profile`, `seed` actions
- `bench-plain.cfm` — the same queries without Wheels

Copy them into a **scratch copy** of the repo's demo app (`app/models`,
`app/controllers`, `public`) and create the 200-row table through `/bench/seed`.
Do not commit the copied app files to the demo app.

## Load

`loadgen.py` opens a target URL at a fixed RPS for a duration and reports
successful RPS, p50/p95/p99 (client-side), errors, CPU seconds, CPU %, and CPU
per request. CPU % is **process-relative**: the JVM's user+system CPU seconds
divided by wall seconds, i.e. percent of one core, not a host-wide percentage.
It accepts a JVM pid for CPU accounting (psutil required); on a host where
`ps`/`top` are blocked, use psutil or run the server in a 1-vCPU container and
read `docker stats`.

```bash
python loadgen.py URL 50 10 8 PID
```

This pilot used 3 runs of **50 RPS for 10 s**, not the full 20-minute ramp and
5-minute steady profiles in §6; those remain unverified (see the results doc).
