# Could Wheels get Laravel Rust's 18×?

**Status:** analysis and recommendation, 2026-12-01. This is not a plan and not a
commitment; it exists to answer one question with evidence so the same question is
not re-litigated from vibes.

**Question:** Laravel shipped [Laravel Rust](https://laravel.com/rust) and a
[benchmark claiming 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark).
Could Wheels do the same, and what can we learn from the RustCFML effort?

**Short answer:** the 18× is real but it is mainly *headroom and CPU cost under
saturation on a trivial read-only workload*, produced by changing the language and the
concurrency model. Wheels cannot get it by changing its engine — we already measured that
path and it was not faster. Getting an 18×-class number would mean building a *different
framework in Rust*, which is a new product rather than a faster Wheels.

---

## 1. What Laravel actually shipped

Laravel Rust is a **full-stack Rust framework** — "Laravel, reimagined in Rust." You write
Rust: typed models with compile-time-checked columns, async handlers, queues, durable
workflows, Inertia, auth, broadcasting. It is first-party and in beta, and it ships on
Laravel Cloud.

It is **not** a transpiler, an interpreter, or a compatibility layer. **Existing PHP
Laravel applications do not run on it.** What carries across is the framework's shape and
conventions, not the code. That distinction is the whole analysis: they changed the
language and kept the ideas.

## 2. What the 18× actually measures

The numbers come from the published harness
([laravel/laravel-framework-benchmarking-2026](https://github.com/laravel/laravel-framework-benchmarking-2026)),
which is unusually well documented — the README gives instance sizes, env vars, worker
counts, k6 profiles and the exact window-selection rule. Every claim below is from that
README or the blog post, not from secondary reporting.

**Headline:** 1,774 RPS (Laravel Rust) vs 97 RPS (Laravel PHP) — 18.3×.

**Method:** k6 ramps from 1 to 2,000 RPS over 20 minutes; each framework's score is its
best 10-second window with zero HTTP failures. The README states plainly: *"the ramp
deliberately overloads every app."*

**Workload:** two read-only endpoints (`GET /api/v1/chirps` paginated feed,
`GET /api/v1/chirps/{id}`), on a deliberately tiny dataset — 200 chirps, 10 authors — so
the test measures the framework, not MySQL. Mix is 50% latest feed, 20% next page, 10%
previous page, 20% detail. No writes, no meaningful joins, no business logic.

**Infrastructure:** every app gets **1 vCPU / 4 GiB**. The worker configuration is where
this gets interesting:

| app | concurrency model |
|---|---|
| Laravel PHP | Laravel 13 + Eloquent, Octane on FrankenPHP, `OCTANE_WORKERS=4` |
| Django | gunicorn, `--workers 2 --worker-class sync --threads 1` |
| Rails | Puma, `WEB_CONCURRENCY=0`, `RAILS_MAX_THREADS=3` |
| Rocket | `ROCKET_WORKERS=1` |
| Beego, Laravel Rust | event-loop / async runtime |

### Three things that change how the number should be read

**(a) It is not a Laravel-Rust-specific advantage.** The three compiled/async stacks
cluster tightly: Laravel Rust 1,774, Rocket 1,623, Beego 1,596. Laravel Rust is ~9% ahead
of a plain Rocket app. The 18× is the gap between *that cluster* and the interpreted
stacks (Rails 253, Django 183, PHP 97), not evidence that Laravel Rust is specially fast.

**(b) Much of it is the concurrency model, not instruction throughput.** On a single
vCPU, four PHP worker processes can serve roughly four concurrent requests; an async
server multiplexes thousands of in-flight connections over one thread. That is a
structural difference, amplified by the 1-vCPU allocation — and it shows up as queueing:
Laravel PHP's p50 is 1,995 ms at saturation, which is waiting, not computing.

**(c) At a realistic load, latency was comparable.** The harness also runs a `steady`
profile — 50 RPS for 5 minutes — and the reported result is that all six frameworks
handled it with comparable latency. The difference was **CPU**: roughly 52% for Laravel
PHP versus 4–5% for the compiled stacks at the same throughput. So the 18× is a
**headroom and cost** number, not a stopwatch number. The honest reading is: *"PHP
collapsed under deliberate overload while Rust kept climbing, and Rust costs ~10× less CPU
to serve the same traffic."* Both are real; neither is "your app is 18× faster."

### And it is not free

The same harness measured 100 cold builds per framework: **Laravel Rust had the slowest
cold builds on Cloud.** Incremental local rebuilds are fast on an M4 Pro. So you pay at
compile time in CI and infrastructure — a trade that matters a great deal to a
test-heavy, CI-heavy project.

**Incentive caveat, stated plainly:** this benchmark was run by Laravel, about a Laravel
product, compared against Laravel's own older product, by a Laravel staff member. The
method is documented and reproducible and the author invites corrections — but it is a
first-party comparison and should be read as such.

## 3. Why this does not map onto Wheels

Wheels is three separable layers:

1. **Language** — CFML.
2. **Engine** — Lucee, Adobe CF, BoxLang, RustCFML.
3. **Framework** — Wheels: ActiveRecord, routing, migrations, the conventions.

Laravel changed layers 1 and 3 together. Wheels' value proposition *is* layer 1: existing
CFML applications, engine portability, CFML developers, and CFML hosting. A Rust rewrite
does not speed up Wheels — it produces a different framework that no existing Wheels app
can use.

**The engine path is already measured, and it lost.** RustCFML is the closest thing to
"Rust inside Wheels": it reimplements the CFML runtime in Rust while keeping the language.
On our own core suite the result was **105s on RustCFML vs 83.7s on Lucee** (2026-11-06);
an earlier 52.6 vs 60.9 result did not reproduce. Source:
[test-suite-wall-time.md](../testing/test-suite-wall-time.md).

That is the important negative result, because it isolates the variable. RustCFML removes
the JVM and the interpreted runtime — exactly the overhead the Laravel benchmark
attributes the 18× to — and yet a representative Wheels workload was **not faster**. Two
plausible reasons, both visible in our own data:

- **The workload is not the benchmark's workload.** Real Wheels suites and apps are
  bound by database round-trips, ORM mapping and fixed setup, not by interpreter
  dispatch on a hot read loop. A framework in Rust would still wait on MySQL.
- **Application-level engine coupling is deep.** PMX and CounterPro each use JVM/Lucee
  APIs in roughly **180 files** (`CreateObject("java")`, `cfadmin`, JDBC datasource
  registration). An engine port is XL effort *and* changes test fidelity.

**We already found where Wheels' time actually goes, and it is not compute.** Measured CI
wall time is dominated by fixed cost: ~7m24s of setup per PMX job, 3–5 minutes of
per-shard setup, and a gates stage that became the long pole at 13m11s. Sharding took PMX
from 38m53s to 25m47s. A language-level speedup targets a cost Wheels mostly does not pay.

## 4. What an 18×-class number would actually require

| path | what it is | effort | verdict |
|---|---|---|---|
| **A. New framework in Rust** | A Wheels-shaped framework (ActiveRecord, conventions) written in Rust. This is what Laravel did. | XXL, multi-year | A **different product**. Every existing Wheels app is CFML and would not run. Ecosystem, docs and trust re-earned from zero. |
| **B. Rust engine** | The RustCFML bet: keep CFML, rewrite the runtime. | XL | **Measured no win** on our suite (105s vs 83.7s), plus ~180 coupled files per app. |
| **C. Rust hot paths behind a native boundary** | Keep CFML and Wheels; push a specific hotspot (query hydration, serialization) into Rust via JNI/extension. | L–XL, speculative | The only "keep Wheels, get Rust" option. Ceiling is low because the measured engine-level delta was ≈0, so there is little framework overhead to reclaim. |

None of A, B, C is "make Wheels 18× faster." A and B change what Wheels *is*; C is narrow
and the evidence says the headroom is thin.

## 5. What does transfer

These are the durable lessons, and only the first two are actionable now:

1. **Measure at the operating point, not at saturation.** Two profiles — a ramp for
   headroom and a steady load for real latency and CPU. Our performance artifacts measure
   *test-suite wall time*; we have no comparable throughput/CPU-per-request profile for
   serving requests. If we want to make a claim about Wheels performance, that is the
   instrument to build first.
2. **Track CPU per request as the cost metric.** The genuinely persuasive part of the
   Laravel result is not the RPS graph, it is ~52% vs ~5% CPU for identical throughput.
   That is a hosting bill. Wheels has no equivalent number.
3. **Compile-time-typed models are a correctness and experience win, not a speed win.**
   Typed columns that fail the build rather than the request are the most transferable
   idea in Laravel Rust — and CFML can approximate much of it with better validation and
   introspection without changing languages.
4. **Intelligence about the workload beats language choice.** Their 18× comes from a
   workload where the framework *is* the cost. Wheels apps are typically database- and
   I/O-bound, where the language matters far less.

## 6. Recommendation

**Do not pursue a Rust rewrite of Wheels as a performance play.** The engine variant has
already been measured and does not pay for a representative workload, and the framework
variant is a new product with a multi-year effort and no path for existing apps.

If the community wants Rust, the honest framing to put in front of it is: *a new
Wheels-inspired framework in Rust*, or *a renewed bet on RustCFML as the engine* — both
XXL, and the second already has a negative measurement.

**Revisit this recommendation only if** one of these becomes true:

- RustCFML closes the gap on a representative suite (e.g. matches or beats Lucee on the
  full core suite across several runs, not one lucky result); or
- a real Wheels application is profiled and the bottleneck is demonstrably interpreter or
  framework dispatch rather than database, I/O or setup cost; or
- the JVM's per-request overhead becomes the measured constraint on a production app
  while the database sits idle.

Until one of those holds, the lever with evidence behind it remains what we have been
doing: fewer round-trips, less fixed setup, better query shape, and sharding.

## 7. Caveats and what is not verified here

- I did not run the Laravel benchmarks. All Laravel figures are quoted from the published
  post and the benchmark harness README.
- All Wheels figures are recalled from our recorded measurements in
  [test-suite-wall-time.md](../testing/test-suite-wall-time.md); they were not re-measured
  for this analysis.
- The 50 RPS steady-load result and the CPU percentages are reported by the benchmark's
  authors and summarised in secondary coverage; the harness documents the `steady`
  profile, but the per-framework CPU table itself comes from the blog post, which is a
  first-party source (see §2 incentive caveat).
- The concurrency-model explanation in §2(b) is inference from the published worker
  configuration and the queueing-shaped latency, not something the authors assert.
