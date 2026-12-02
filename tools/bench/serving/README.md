# Request-serving benchmark harness

Pilot harness for the experiment recommended in
`.ai/wheels/performance/rust-rewrite-analysis.md` (PR #4727): measure a Wheels
list/detail route against a plain-CFML endpoint on the same engine, at 1 vCPU /
4 GiB, with the Laravel-benchmark shapes (list + detail, 200 rows, no writes).

This is a benchmark, not a test. It is not wired into CI.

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
successful RPS, p50/p95/p99, errors, CPU seconds, CPU %, and CPU per request.
It accepts a JVM pid for CPU accounting (psutil required); on a host where
`ps`/`top` are blocked, use psutil or run the server in a 1-vCPU container and
read `docker stats`.

```bash
python loadgen.py URL 50 10 8 PID
```

This pilot used 3 runs of **50 RPS for 10 s**, not the full 20-minute ramp and
5-minute steady profiles in §6; those remain unverified (see the results doc).
